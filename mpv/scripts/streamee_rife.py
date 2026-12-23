"""RIFE frame generation using Streamee's optional managed runtime."""

import os
import json
import re
import shutil
import sys
import tempfile
import weakref
from collections import deque
from fractions import Fraction
from threading import Lock, Thread
# perf_counter: Python 3.12 implements monotonic() with the 15.6 ms Windows
# tick, coarser than one interpolated frame.
from time import localtime, perf_counter, sleep, strftime, time as wall_time

import vapoursynth as vs


core = vs.core

local_app_data = os.environ.get("LOCALAPPDATA", os.path.expanduser(r"~\AppData\Local"))
runtime_dir = os.environ.get(
    "STREAMEE_RIFE_RUNTIME",
    os.path.join(local_app_data, "Streamee", "rife-runtime", "v15.16"),
)
model_name = os.environ.get("STREAMEE_RIFE_MODEL", "4.6")
multiplier = max(2, min(3, int(os.environ.get("STREAMEE_RIFE_MULTIPLIER", "2"))))
gpu_streams = max(1, min(2, int(os.environ.get("STREAMEE_RIFE_GPU_STREAMS", "2"))))
processing_mode = os.environ.get("STREAMEE_RIFE_PROCESSING_MODE", "auto").strip().lower()
if processing_mode not in {"auto", "native", "1080", "720"}:
    processing_mode = "auto"
scale_setting = os.environ.get("STREAMEE_RIFE_SCALE", "auto").strip().lower()
valid_scale_settings = {"auto", "0.2", "0.25", "0.4", "0.5", "1.0"}
if scale_setting not in valid_scale_settings:
    scale_setting = "auto"
realtime_playback = os.environ.get("STREAMEE_RIFE_REALTIME") == "1"
# MPV's concurrent-frames value: how many output frames it keeps requested.
queue_frames = int(os.environ.get("STREAMEE_RIFE_QUEUE_FRAMES", "0") or 0)
if queue_frames <= 0:
    # The same defaults as Streamee's launcher (rife_filter_concurrency).
    queue_frames = 12 if model_name == "4.6" and processing_mode == "auto" else 4
queue_frames = max(1, min(32, queue_frames))
# The delivery stage blocks one worker while it waits for a frame, and each
# TensorRT stream blocks one during inference. Keep the remaining workers for
# color conversion and scene detection.
core.num_threads = max(2, min(16, (os.cpu_count() or 8))) + gpu_streams + 1

trt_plugin = os.path.join(runtime_dir, "vstrt.dll")
model_path = os.path.join(runtime_dir, "models", "rife", f"rife_v{model_name.replace('-', '_')}.onnx")

for required_path in (trt_plugin, model_path):
    if not os.path.isfile(required_path):
        raise RuntimeError(f"Streamee RIFE runtime file is missing: {required_path}")

if not hasattr(core, "trt"):
    core.std.LoadPlugin(trt_plugin)

if runtime_dir not in sys.path:
    sys.path.insert(0, runtime_dir)

import vsmlrt  # noqa: E402
from vsmlrt import Backend, RIFE  # noqa: E402


# Half-scale graph rewriting saves a derived ONNX model beside the source model.
# Keep both the source copy and derived graph in Streamee's writable cache rather
# than attempting to modify the runtime installed under Program Files.
model_cache_root = os.path.join(local_app_data, "Streamee", "rife-cache", "models")
cached_model_dir = os.path.join(model_cache_root, "rife")
cached_model_path = os.path.join(cached_model_dir, os.path.basename(model_path))
os.makedirs(cached_model_dir, exist_ok=True)
if not os.path.isfile(cached_model_path) or os.path.getsize(cached_model_path) != os.path.getsize(model_path):
    temporary_model_path = f"{cached_model_path}.{os.getpid()}.tmp"
    shutil.copy2(model_path, temporary_model_path)
    os.replace(temporary_model_path, cached_model_path)
vsmlrt.models_path = model_cache_root


def model_number(name: str) -> int:
    parts = re.split(r"[._-]", name)
    major = int(parts[0])
    minor = int(parts[1])
    number = major * (10 if len(parts[1]) == 1 else 100) + minor
    if "lite" in name:
        number = number * 10 + 1
    if number < 30:
        return 46
    return number


class RifePlaybackGuard:
    """Decide for each frame whether RIFE or the source frame is shown.

    The goal is the smoothest picture, not a free GPU. MPV keeps a bounded
    number of output requests in flight. Each frame may wait for RIFE only
    until that queue would run dry; a late frame is replaced by its source
    frame at once, so a slow frame costs cadence instead of a dropped frame.

    Interpolation stops (bypass: every frame shows its source) only when it
    makes playback worse than the source cadence would be:
      * RIFE is too slow: half of the generated frames miss their deadline;
      * an overload starts: many dropped frames and late frames in one second;
      * MPV keeps dropping frames for several seconds;
      * the A/V offset stays large.
    A short burst of dropped frames happens on an idle system too and changes
    nothing. A burst that returns tightens the per-frame deadline; late frames
    and clean playback relax it.

    During a bypass, probes that are never shown measure RIFE the whole time,
    so free capacity is seen as soon as it returns. They first warm the GPU
    with one request per stream, then run at the playback rate. Interpolation
    resumes when nearly all probes of the last few seconds met their deadline.
    """

    # Bypass when RIFE is too slow: this share of generated frames was late
    # over a window that holds enough frames and time to rule out a blip.
    LATE_WINDOW = 2.0
    LATE_SPAN = 1.0
    LATE_FRAMES = 12
    LATE_RATIO = 0.5
    # Bypass when MPV keeps dropping: DROPS_PER_SECOND or more in at least
    # DROP_BUSY_SECONDS of the last DROP_SECONDS seconds. A burst on an idle
    # system (up to four drops, measured) ends within one second.
    DROP_SECONDS = 4
    DROP_BUSY_SECONDS = 3
    DROPS_PER_SECOND = 2
    # A burst of drops that returns within BURST_REPEAT seconds tightens the
    # deadline by one step. A single burst does not: on an idle system one
    # comes about every 30 s (measured), and a tighter deadline then only
    # turned on-time frames into late ones.
    BURST_WINDOW = 1.0
    BURST_DROPS = 2
    BURST_REPEAT = 10.0
    # Bypass at once when an overload starts: MPV drops many frames and RIFE
    # is late in the same second. Measured: at most 4 drops a second on an idle
    # system, 36 or more when a load starts. A stalled video output (a moved
    # window) also drops many frames, but RIFE is then on time.
    SURGE_DROPS = 8
    SURGE_LATE = 4
    # A dropped frame is traced with the timing of the frames before it. MPV
    # reports a drop a few polls late, hence the horizon.
    DROP_TRACE_HORIZON = 1.5
    DROP_TRACE_INTERVAL = 0.5
    TIMING_MEMORY = 3.0
    # Bypass when the A/V offset stays above the limit. One sample over it is
    # jitter (a seek, a window move).
    LAG_LIMIT = 0.1
    LAG_HOLD = 1.0
    # MPV's feedback arrives up to a few polls late. Drops reported just after
    # interpolation resumes happened while source frames were shown.
    FEEDBACK_GRACE = 0.5
    # MPV needs a frame before its request queue runs dry. Measured with a
    # queue of 12 (11 frame times = 229 ms): MPV dropped frames after a RIFE
    # frame that took about 210 ms or more, and almost never below that. Two
    # frame times of margin put the deadline at that limit, so such a frame
    # shows its source instead of making MPV drop frames.
    DELIVERY_MARGIN = 2
    # The deadline is a share of that time: drops that return shrink it, late
    # frames or clean playback restore it.
    BUDGET_FLOOR = 0.25
    BUDGET_STEP = 0.7
    BUDGET_GROWTH_INTERVAL = 10.0
    # Probes start soon after a bypass and then never stop. Results during the
    # warm-up are ignored because an idle GPU needs time to ramp up, and a full
    # queue sent to it at once starves the video output.
    PROBE_DELAY = 1.0
    TRIAL_WARMUP = 1.0
    TRIAL_GAP = 0.5
    # Interpolation resumes when the probes of the last CLEAN seconds were
    # nearly all on time. Under load single seconds look clean by chance
    # (measured: one in four), and a wrong resume costs dozens of dropped
    # frames, so one clean second is not enough.
    CLEAN_FIRST = 3.0
    CLEAN_MAX = 12.0
    TRIAL_LATE_RATIO = 0.1
    TRIAL_PROBE_RATE = 4
    PROBING_TRACE_INTERVAL = 5.0
    # Probes pause when they fail or when MPV drops frames while they run.
    RETRY_FIRST = 2.0
    RETRY_MAX = 6.0
    HEALTHY_RESET = 5.0
    # A bypass soon after interpolation resumed means the probes did not
    # predict real playback. Each such flap doubles the clean time the next
    # resume needs, so an unstable pipeline does not switch the picture on and
    # off every few seconds, and free capacity is still used within seconds.
    FLAP_WINDOW = 20.0
    FLAP_RESET = 60.0

    def __init__(self, multiplier, gpu_streams, queue_frames=4, clock=perf_counter, report=None):
        self.multiplier = multiplier
        self.gpu_streams = gpu_streams
        self.queue_frames = max(1, int(queue_frames))
        self.clock = clock
        self.report = report or (lambda message: None)
        self.lock = Lock()
        self.speed = 1.0
        self.state = "interpolating"
        self.color_bypass = False
        # RIFE requests that have not completed, including abandoned late ones:
        # n -> (issued_at, duration, shadow, cold).
        self.inflight = {}
        # Raced frames that have not been delivered: n -> (issued_at, duration, cold).
        self.awaiting = {}
        # Work issued before the first inference finished pays one-time GPU
        # initialization; its lateness does not describe playback capacity.
        self.warm = False
        # Generated frames shown while interpolating: (time, late).
        self.shown = deque()
        # Times of frames MPV dropped while interpolating.
        self.dropped = deque()
        self.burst_at = None
        self.loosened_at = None
        self.retry_at = 0.0
        self.retry_delay = self.RETRY_FIRST
        self.healthy_since = None
        self.trial_started = None
        self.trial_touched = None
        # Measured probes of the last clean_need seconds: (time, late).
        self.probes = deque()
        self.probing_traced_at = None
        self.clean_need = self.CLEAN_FIRST
        self.original_frames = 0
        self.generated_frames = 0
        self.fallback_frames = 0
        self.budget_scale = 1.0
        self.budget_grown_at = None
        self.presented_drops = None
        self.lagging_since = None
        self.resumed_at = None
        # Decisions for the trace file; the bridge thread writes them.
        self.events = deque(maxlen=256)
        # Timing of generated frames since the last statistics line: seconds
        # from the request to RIFE's result, and from the request to delivery.
        self.rife_times = []
        self.shown_times = []
        # Longest wait of one delivery for RIFE, and longest pause between
        # two deliveries, since the last statistics line.
        self.wait_max = 0.0
        self.gap_max = 0.0
        self.delivered_at = None
        # The same samples for the last seconds, to explain a dropped frame:
        # (time, RIFE seconds) and (time, shown seconds, waited, gap).
        self.recent_rife = deque()
        self.recent_shown = deque()
        self.drop_traced_at = None
        # Optional stage profile: (requests in flight, input, RGB, RIFE, YUV seconds).
        self.stage_samples = []

    def _trace(self, event, **numbers):
        details = [
            f"{key}={value:.3f}" if isinstance(value, float) else f"{key}={value}"
            for key, value in numbers.items()
        ]
        self.events.append(" ".join([event, *details, f"deadline={self.budget_scale:.2f}"]))

    def drain_events(self):
        with self.lock:
            events = list(self.events)
            self.events.clear()
            return events

    def take_timing(self):
        """Return and reset (RIFE seconds, shown seconds, longest wait, longest gap)."""
        with self.lock:
            timing = self.rife_times, self.shown_times, self.wait_max, self.gap_max
            self.rife_times, self.shown_times, self.wait_max, self.gap_max = [], [], 0.0, 0.0
            return timing

    def add_stages(self, sample):
        with self.lock:
            if self.state == "interpolating" and len(self.stage_samples) < 4096:
                self.stage_samples.append((len(self.inflight), *sample))

    def take_stages(self):
        with self.lock:
            samples, self.stage_samples = self.stage_samples, []
            return samples

    def _explain_drop(self, now, count):
        """Trace what the last frames looked like when MPV dropped some."""
        if self.drop_traced_at is not None and now - self.drop_traced_at < self.DROP_TRACE_INTERVAL:
            return
        self.drop_traced_at = now
        horizon = self.DROP_TRACE_HORIZON
        rife = [seconds for at, seconds in self.recent_rife if now - at <= horizon]
        shown = [sample for sample in self.recent_shown if now - sample[0] <= horizon]
        late = sum(1 for at, was_late in self.shown if was_late and now - at <= horizon)
        self._trace(
            "mpv-drop", drops=count, late=late, frames=len(shown),
            rife_ms=round(max(rife, default=0.0) * 1000),
            shown_ms=round(max((sample[1] for sample in shown), default=0.0) * 1000),
            wait_ms=round(max((sample[2] for sample in shown), default=0.0) * 1000),
            gap_ms=round(max((sample[3] for sample in shown), default=0.0) * 1000),
        )

    def snapshot(self):
        with self.lock:
            fallback = self.color_bypass or self.state == "fallback"
            return {
                "mode": "fallback" if fallback
                else "trial" if self.state == "trial" or not self.warm
                else "interpolating",
                "fallbackReason": "color-metadata" if self.color_bypass
                else "processing" if self.state == "fallback" else None,
                "speed": self.speed,
                "originalFrames": self.original_frames,
                "generatedFrames": self.generated_frames,
                "fallbackFrames": self.fallback_frames,
            }

    def budget(self, duration):
        # A request issued now is displayed after the frames already queued
        # ahead of it, less the margin MPV needs to show it on time.
        wall = duration / self.speed
        return max(0.75 * wall, (self.queue_frames - self.DELIVERY_MARGIN) * wall * self.budget_scale)

    def observe(self, drops, avsync=None):
        """Account for frames MPV dropped or showed late after delivery."""
        with self.lock:
            now = self.clock()
            previous, self.presented_drops = self.presented_drops, drops
            if previous is None or drops < previous:
                # First report after a reload, or a new file reset the counter.
                return
            if avsync is None or abs(avsync) <= self.LAG_LIMIT:
                self.lagging_since = None
            elif self.lagging_since is None:
                self.lagging_since = now
            if self.state == "trial" and drops > previous:
                # Source frames must stay smooth: if MPV drops frames while
                # the probes run, the probes may be the cause.
                self.dropped.extend([now] * min(drops - previous, 16))
                while now - self.dropped[0] >= self.BURST_WINDOW:
                    self.dropped.popleft()
                if len(self.dropped) >= self.BURST_DROPS:
                    self._pause_probes(now, "mpv-drops", drops=len(self.dropped))
            if self.state != "interpolating" or not self.warm:
                self.lagging_since = None
                return
            if self.resumed_at is not None and now - self.resumed_at < self.FEEDBACK_GRACE:
                self.lagging_since = None
                return
            if self.lagging_since is not None and now - self.lagging_since >= self.LAG_HOLD:
                self._bypass(now, "av-offset", avsync=float(avsync))
                return
            if drops == previous:
                return
            # One report of many drops is one stall (a seek, a moved window);
            # it must not weigh more than a real burst does.
            self._explain_drop(now, drops - previous)
            self.dropped.extend([now] * min(drops - previous, 16))
            while now - self.dropped[0] >= self.DROP_SECONDS:
                self.dropped.popleft()
            seconds = [0] * self.DROP_SECONDS
            for at in self.dropped:
                seconds[int(now - at)] += 1
            if self._surge(now):
                return
            if sum(count >= self.DROPS_PER_SECOND for count in seconds) >= self.DROP_BUSY_SECONDS:
                self._bypass(now, "mpv-drops", drops=len(self.dropped), seconds="/".join(map(str, seconds)))
                return
            if seconds[0] >= self.BURST_DROPS and (
                    self.burst_at is None or now - self.burst_at >= self.BURST_WINDOW):
                repeated = self.burst_at is not None and now - self.burst_at <= self.BURST_REPEAT
                self.burst_at = now
                if repeated and self.budget_scale > self.BUDGET_FLOOR:
                    # Frames that met this filter's deadline still reached the
                    # screen late, so the deadline overstates MPV's lookahead.
                    self.budget_scale = max(self.BUDGET_FLOOR, self.budget_scale * self.BUDGET_STEP)
                    self.budget_grown_at = now
                    self._trace("deadline-tightened", drops=seconds[0])

    def set_speed(self, speed):
        speed = max(0.01, min(100.0, float(speed)))
        with self.lock:
            if abs(speed - self.speed) < 0.0001:
                return
            self.speed = speed
            self.shown.clear()
            self.dropped.clear()
            now = self.clock()
            if self.state == "fallback":
                # Capacity that failed at one rate may suffice at another.
                self.retry_at = now
            elif self.state == "trial":
                self._begin_trial(now)

    def _surge(self, now):
        """Bypass at once if an overload has just started."""
        drops = sum(1 for at in self.dropped if now - at < self.BURST_WINDOW)
        if drops < self.SURGE_DROPS:
            return False
        late = sum(1 for at, was_late in self.shown if was_late and now - at < self.BURST_WINDOW)
        if late < self.SURGE_LATE:
            return False
        self._bypass(now, "overload", drops=drops, late=late)
        return True

    def _bypass(self, now, reason, **numbers):
        """Leave interpolation: every frame shows its source until probes pass."""
        if self.resumed_at is not None and now - self.resumed_at < self.FLAP_WINDOW:
            self.clean_need = min(self.CLEAN_MAX, self.clean_need * 2)
        self.report(f"RIFE bypassed ({reason}); using source frames")
        self._trace("bypass", reason=reason, need=float(self.clean_need), **numbers)
        self._wait(now, self.PROBE_DELAY)

    def _wait(self, now, hold):
        self.state = "fallback"
        self.shown.clear()
        self.dropped.clear()
        self.healthy_since = None
        self.lagging_since = None
        self.resumed_at = None
        self.burst_at = None
        self.retry_at = now + hold

    def _begin_trial(self, now):
        self.state = "trial"
        self.trial_started = self.trial_touched = now
        self.probes.clear()
        self.dropped.clear()
        self.probing_traced_at = now

    def _pause_probes(self, now, reason, **numbers):
        self._trace("probes-paused", reason=reason, retry=float(self.retry_delay), **numbers)
        self._wait(now, self.retry_delay)
        self.retry_delay = min(self.RETRY_MAX, self.retry_delay * 2)

    def _nominal(self, duration):
        # Probes are measured against the full deadline. Drops during the
        # overload tightened the live deadline, and that state has ended.
        return max(0.75, self.queue_frames - self.DELIVERY_MARGIN) * duration / self.speed

    def _judge_trial(self, now):
        measured_from = self.trial_started + self.TRIAL_WARMUP
        need = self.clean_need
        while self.probes and now - self.probes[0][0] > need:
            self.probes.popleft()
        if now - measured_from < need:
            return
        overdue = sum(
            1 for issued_at, duration, shadow, _ in self.inflight.values()
            if shadow and issued_at >= measured_from and now - issued_at > self._nominal(duration)
        )
        late = overdue + sum(1 for _, was_late in self.probes if was_late)
        total = overdue + len(self.probes)
        if total < self.TRIAL_PROBE_RATE * need or late > self.TRIAL_LATE_RATIO * total:
            if now - self.probing_traced_at >= self.PROBING_TRACE_INTERVAL:
                self.probing_traced_at = now
                self._trace("probing", late=late, probes=total, need=float(need))
            return
        self.state = "interpolating"
        self.shown.clear()
        self.dropped.clear()
        self.probes.clear()
        self.healthy_since = now
        self.resumed_at = now
        # Start from the full deadline; new drops tighten it again at once.
        self.budget_scale = 1.0
        self.budget_grown_at = now
        self.report("RIFE recovered; resuming interpolation")
        self._trace("resumed", late=late, probes=total, need=float(need))

    def _shown(self, now, late):
        """Record a generated frame; decide whether RIFE is too slow."""
        self.shown.append((now, late))
        while now - self.shown[0][0] > self.LATE_WINDOW:
            self.shown.popleft()
        if not late or self._surge(now):
            return
        recent = sum(1 for at, was_late in self.shown if was_late and now - at <= self.BURST_WINDOW)
        mpv_clean = not self.dropped or now - self.dropped[-1] > self.LATE_WINDOW
        if (self.budget_scale < 1.0 and mpv_clean and recent >= self.BURST_DROPS
                and (self.loosened_at is None or now - self.loosened_at >= self.BURST_WINDOW)):
            # MPV shows every frame, but a deadline tightened by earlier
            # drops now expires: relax it one step and measure again.
            self.loosened_at = now
            self.budget_scale = min(1.0, self.budget_scale / self.BUDGET_STEP)
            self.budget_grown_at = now
            self.shown.clear()
            self._trace("deadline-relaxed", late=recent)
            return
        frames = len(self.shown)
        late_frames = sum(1 for _, was_late in self.shown if was_late)
        if (frames >= self.LATE_FRAMES and now - self.shown[0][0] >= self.LATE_SPAN
                and late_frames >= self.LATE_RATIO * frames):
            self._bypass(now, "rife-late", late=late_frames, frames=frames)

    def issue(self, n, duration, use_source=False):
        """Return "race", "shadow", or None for frame n's RIFE request."""
        with self.lock:
            now = self.clock()
            self.color_bypass = bool(use_source)
            if use_source:
                return None
            if self.state == "fallback" and now >= self.retry_at and not self.inflight:
                # Old inference must drain before a probe can measure capacity.
                self._begin_trial(now)
            if self.state == "trial":
                if now - self.trial_touched > self.TRIAL_GAP and not self.inflight:
                    # Playback paused during the probes; measure again.
                    self._begin_trial(now)
                self.trial_touched = now
                self._judge_trial(now)
            if self.state == "fallback":
                return None
            if self.state == "trial":
                measuring = now - self.trial_started >= self.TRIAL_WARMUP
                limit = self.queue_frames if measuring else min(self.queue_frames, self.gpu_streams)
                if len(self.inflight) >= limit:
                    if measuring:
                        # RIFE still owes a full queue: this probe is late.
                        self.probes.append((now, True))
                    return None
                self.inflight[n] = (now, duration, True, False)
                return "shadow"
            # Until the engine has produced a frame, one request per stream is
            # enough to warm it; more would only compete with decoding.
            limit = self.queue_frames if self.warm else min(self.queue_frames, self.gpu_streams)
            if len(self.inflight) >= limit:
                # The GPU still owes a full queue of earlier frames; adding
                # work would only lengthen the backlog. This slot shows its
                # source frame on time, which counts as a late RIFE frame.
                if (self.warm and n % self.multiplier
                        and not any(item[3] for item in self.inflight.values())):
                    self._shown(now, True)
                return None
            cold = not self.warm
            self.inflight[n] = (now, duration, False, cold)
            self.awaiting[n] = (now, duration, cold)
            return "race"

    def deadline(self, n):
        """Return the latest time frame n may wait for RIFE, or None to not wait."""
        with self.lock:
            item = self.awaiting.get(n)
            # Inference queued behind engine initialization cannot finish in
            # time; show its source frame instead of waiting for the deadline.
            if item is None or self.state != "interpolating" or item[2]:
                return None
            issued_at, duration, _ = item
            # Count late input against RIFE: an interpolated frame needs the
            # next source frame, while its source fallback is already here.
            return issued_at + self.budget(duration)

    def completed(self, n, ok=True):
        with self.lock:
            now = self.clock()
            item = self.inflight.pop(n, None)
            if item is None:
                return
            issued_at, duration, shadow, _ = item
            # Original slots never reach TensorRT; only an inferred frame
            # proves that engine initialization has finished.
            if not self.warm and n % self.multiplier:
                self.warm = True
                if self.state == "interpolating":
                    self.healthy_since = now
            if not shadow and not item[3] and n % self.multiplier and self.state == "interpolating":
                self.rife_times.append(now - issued_at)
                self.recent_rife.append((now, now - issued_at))
                while now - self.recent_rife[0][0] > self.TIMING_MEMORY:
                    self.recent_rife.popleft()
            if not shadow or self.state != "trial":
                return
            if not ok:
                self._pause_probes(now, "inference-error")
                return
            if issued_at < self.trial_started + self.TRIAL_WARMUP:
                return
            self.probes.append((now, now - issued_at > self._nominal(duration)))
            self._judge_trial(now)

    def delivered(self, n, interpolated, waited=0.0):
        """Record whether frame n was shown from RIFE or from the source."""
        with self.lock:
            now = self.clock()
            item = self.awaiting.pop(n, None)
            generated = n % self.multiplier != 0
            gap = now - self.delivered_at if self.delivered_at is not None else 0.0
            self.delivered_at = now
            if self.state == "interpolating" and self.warm and gap < 1.0:
                # A longer gap is a pause or a seek, not a late frame.
                self.wait_max = max(self.wait_max, waited)
                self.gap_max = max(self.gap_max, gap)
                shown_after = now - item[0] if item is not None and generated and interpolated else 0.0
                if shown_after:
                    self.shown_times.append(shown_after)
                self.recent_shown.append((now, shown_after, waited, gap))
                while now - self.recent_shown[0][0] > self.TIMING_MEMORY:
                    self.recent_shown.popleft()
            if not generated:
                self.original_frames += 1
            elif interpolated:
                self.generated_frames += 1
            else:
                self.fallback_frames += 1
            if item is None or self.state != "interpolating" or item[2]:
                return
            if interpolated and self.healthy_since is not None:
                if now - self.healthy_since >= self.HEALTHY_RESET:
                    self.retry_delay = self.RETRY_FIRST
                if now - self.healthy_since >= self.FLAP_RESET:
                    self.clean_need = self.CLEAN_FIRST
                grown_at = max(self.healthy_since, self.budget_grown_at or self.healthy_since)
                if self.budget_scale < 1.0 and now - grown_at >= self.BUDGET_GROWTH_INTERVAL:
                    self.budget_scale = min(1.0, self.budget_scale * 1.15)
                    self.budget_grown_at = now
            if generated:
                self._shown(now, not interpolated)


class RifePlaybackBridge:
    """Exchange bounded playback telemetry with Streamee's MPV controller.

    All file access runs on a background thread. Inside MPV a single open() of
    these small files can block for over 100 ms, and VapourSynth runs frame
    callbacks one at a time, so I/O on the frame path stalls every frame behind
    it. Frame callbacks only read the values cached here.
    """

    POLL_INTERVAL = 0.1
    PUBLISH_INTERVAL = 0.5
    GENERATION_KEY = "STREAMEE_RIFE_BRIDGE_GENERATION"
    # Without fresh reports the last A/V offset describes nothing; a stale
    # large value must not hold interpolation off.
    FEEDBACK_MAX_AGE = 2.0
    # The trace file records every guard decision and a periodic summary, so
    # a wrong bypass can be explained from numbers instead of guessed.
    STATS_INTERVAL = 5.0
    TRACE_MAX_BYTES = 1_000_000
    # Every player process writes its own trace file. Old ones are removed so
    # they do not collect in the state directory.
    TRACE_KEEP_SECONDS = 7 * 24 * 3600

    def __init__(self, directory=None, pid=None, clock=perf_counter, wall_clock=wall_time, start=True):
        self.pid = pid or os.getpid()
        self.directory = directory or os.environ.get("STREAMEE_RIFE_STATE_DIR", tempfile.gettempdir())
        self.status_path = os.path.join(self.directory, f"streamee-rife-{self.pid}-status.json")
        self.control_path = os.path.join(self.directory, f"streamee-rife-{self.pid}-control.json")
        self.feedback_path = os.path.join(self.directory, f"streamee-rife-{self.pid}-feedback.json")
        self.trace_path = os.path.join(self.directory, f"streamee-rife-{self.pid}-trace.log")
        self.clock, self.wall_clock = clock, wall_clock
        self.last_write = None
        self.last_attempt = None
        self.last_counts = (0, 0)
        self.current_speed = 1.0
        self.last_feedback = None
        self.feedback_at = None
        self.stats_at = None
        self.stats_counts = None
        self.guard = None
        if start:
            self._start()

    def speed(self):
        return self.current_speed

    def feedback(self):
        """Return MPV's (dropped frames, A/V offset) from streamee_rife_feedback.lua."""
        return self.last_feedback

    def attach(self, guard):
        self.guard = guard

    def _start(self):
        # MPV reloads the script on every seek. A newer bridge retires older
        # ones so a single writer owns this player's status file.
        generation = str(int(os.environ.get(self.GENERATION_KEY, "0")) + 1)
        os.environ[self.GENERATION_KEY] = generation
        reference = weakref.ref(self)

        def run():
            bridge = reference()
            if bridge is not None:
                bridge.prune_traces()
            del bridge
            while os.environ.get(self.GENERATION_KEY) == generation:
                bridge = reference()
                if bridge is None:
                    return
                bridge.poll()
                del bridge
                sleep(self.POLL_INTERVAL)

        Thread(target=run, name="streamee-rife-bridge", daemon=True).start()

    def poll(self):
        self.read_control()
        self.read_feedback()
        if self.guard is not None:
            self.publish(self.guard)
            self.trace(self.guard)

    def read_control(self):
        try:
            with open(self.control_path, encoding="utf-8") as source:
                control = json.load(source)
            speed = float(control["speed"])
            age = self.wall_clock() - float(control["updatedAt"])
            if control.get("pid") == self.pid and 0 <= age <= 5 and 0.01 <= speed <= 100:
                self.current_speed = speed
        except (OSError, ValueError, KeyError, TypeError):
            pass

    def read_feedback(self):
        fresh = self._load_feedback()
        now = self.clock()
        if fresh is not None:
            self.last_feedback, self.feedback_at = fresh, now
        elif self.last_feedback is not None and now - self.feedback_at > self.FEEDBACK_MAX_AGE:
            self.last_feedback = (self.last_feedback[0], None)

    def _load_feedback(self):
        try:
            with open(self.feedback_path, encoding="utf-8") as source:
                report = json.load(source)
            drops = report["drops"]
            avsync = report.get("avsync")
            age = self.wall_clock() - float(report["updatedAt"])
            if (report.get("pid") != self.pid or not isinstance(drops, (int, float)) or drops < 0
                    or not -2 <= age <= 5):
                return None
            if not isinstance(avsync, (int, float)) or report.get("paused") or abs(avsync) > 1000:
                avsync = None
            return int(drops), avsync
        except (OSError, ValueError, KeyError, TypeError):
            return None

    def prune_traces(self):
        """Remove the trace files of players that ended long ago."""
        try:
            names = os.listdir(self.directory)
        except OSError:
            return
        now = self.wall_clock()
        for name in names:
            if not (name.startswith("streamee-rife-") and name.endswith("-trace.log")):
                continue
            path = os.path.join(self.directory, name)
            try:
                if path != self.trace_path and now - os.path.getmtime(path) > self.TRACE_KEEP_SECONDS:
                    os.remove(path)
            except OSError:
                pass

    def trace(self, guard):
        lines = guard.drain_events()
        now = self.clock()
        status = guard.snapshot()
        counts = (status["originalFrames"], status["generatedFrames"], status["fallbackFrames"],
                  self.last_feedback[0] if self.last_feedback else 0)
        if self.stats_counts is None:
            self.stats_at, self.stats_counts = now, counts
        elif now - self.stats_at >= self.STATS_INTERVAL:
            moved = [after - before for after, before in zip(counts, self.stats_counts)]
            rife, shown, wait, gap = guard.take_timing()
            stages = guard.take_stages()
            if moved[0] > 0:
                avsync = self.last_feedback[1] if self.last_feedback else None
                timing = ""
                if rife and shown:
                    # Median/95th percentile/maximum, in milliseconds.
                    def spread(samples):
                        ordered = sorted(samples)
                        picks = (ordered[len(ordered) // 2], ordered[int(len(ordered) * 0.95)], ordered[-1])
                        return "/".join(str(round(value * 1000)) for value in picks)
                    timing = (f" rife_ms={spread(rife)} shown_ms={spread(shown)} "
                              f"wait_ms={round(wait * 1000)} gap_ms={round(gap * 1000)}")
                    if stages:
                        # Where the time of a generated frame goes, as
                        # median/95th percentile/maximum per stage.
                        in_flight = sorted(sample[0] for sample in stages)[len(stages) // 2]
                        names = ("input", "rgb", "gpu", "yuv")
                        timing += f" in_flight={in_flight} " + " ".join(
                            f"{name}_ms={spread([sample[index + 1] for sample in stages])}"
                            for index, name in enumerate(names)
                        )
                lines.append(
                    f"stats mode={status['mode']} seconds={now - self.stats_at:.1f} source={moved[0]} "
                    f"generated={moved[1]} source_instead={moved[2]} mpv_drops={max(0, moved[3])} "
                    f"avsync={'none' if avsync is None else format(avsync, '.3f')} "
                    f"deadline={guard.budget_scale:.2f}{timing}"
                )
            self.stats_at, self.stats_counts = now, counts
        if not lines:
            return
        stamp = strftime("%H:%M:%S", localtime(self.wall_clock()))
        try:
            oversized = os.path.getsize(self.trace_path) > self.TRACE_MAX_BYTES
        except OSError:
            oversized = False
        try:
            with open(self.trace_path, "w" if oversized else "a", encoding="utf-8") as output:
                output.writelines(f"{stamp} {line}\n" for line in lines)
        except OSError:
            pass

    def publish(self, guard):
        now = self.clock()
        if self.last_attempt is not None and now - self.last_attempt < self.PUBLISH_INTERVAL:
            return
        self.last_attempt = now
        status = guard.snapshot()
        counts = (status["originalFrames"], status["generatedFrames"])
        elapsed = now - self.last_write if self.last_write is not None else 0
        status.update({
            "pid": self.pid, "updatedAt": self.wall_clock(),
            "sourceFps": (counts[0] - self.last_counts[0]) / elapsed if elapsed > 0 else 0,
            "generatedFps": (counts[1] - self.last_counts[1]) / elapsed if elapsed > 0 else 0,
        })
        temporary = self.status_path + ".tmp"
        try:
            with open(temporary, "w", encoding="utf-8") as output:
                json.dump(status, output, allow_nan=False)
            os.replace(temporary, self.status_path)
            self.last_write, self.last_counts = now, counts
        except (OSError, ValueError):
            pass


class RifeStageClock:
    """Record when each stage of the RIFE branch has a frame ready.

    A diagnostic that is off by default: a file named streamee-rife-profile in
    the state directory turns it on for the next script load. The trace file
    then shows, for the generated frames, the time until the input frame
    arrived, the conversion to RGB, RIFE on the GPU (with the wait for a free
    stream) and the conversion back.
    """

    MARKER = "streamee-rife-profile"
    MEMORY = 512

    def __init__(self, clock=perf_counter):
        self.clock = clock
        self.lock = Lock()
        self.times = {"input": {}, "rgb": {}, "rife": {}}

    @classmethod
    def requested(cls, directory=None):
        directory = directory or os.environ.get("STREAMEE_RIFE_STATE_DIR", tempfile.gettempdir())
        return os.path.isfile(os.path.join(directory, cls.MARKER))

    def stamp(self, node, stage):
        times = self.times[stage]

        def record(n, f):
            with self.lock:
                times.setdefault(n, self.clock())
                if len(times) > self.MEMORY:
                    for old in [key for key in times if key < n - self.MEMORY // 2]:
                        del times[old]
            return f

        return core.std.ModifyFrame(node, clips=node, selector=record)

    def breakdown(self, n, multiplier, issued, completed):
        """Return (input, RGB, RIFE, YUV) seconds of generated frame n, or None."""
        newest_input = n // multiplier + 1
        with self.lock:
            arrived = self.times["input"].get(newest_input)
            converted = self.times["rgb"].get(newest_input)
            inferred = self.times["rife"].get(n)
        if arrived is None or converted is None or inferred is None:
            return None
        # A stage that finished before the request cost this frame nothing.
        converted = max(converted, issued)
        inferred = max(inferred, converted)
        return (
            max(0.0, arrived - issued),
            max(0.0, converted - max(arrived, issued)),
            inferred - converted,
            max(0.0, completed - inferred),
        )


BUDGET_SCALE_KEY = "STREAMEE_RIFE_BUDGET_SCALE"


def guard_playback(source, interpolated, multiplier, gpu_streams, queue_frames=4, realtime=True,
                   source_originals=True, stages=None):
    # Interleave divides each source frame's duration by the multiplier. Both
    # branches therefore have identical timestamps, including variable-rate
    # input. The fallback retains the original pixels and color properties.
    #
    # RIFE does not change an original frame; its branch only converts it to
    # RGB and back. With source_originals those slots show the source frame
    # itself: the exact pixels, and one conversion less per source frame.
    fallback = core.std.Interleave([source] * multiplier)
    guard = RifePlaybackGuard(
        multiplier,
        gpu_streams,
        queue_frames,
        report=lambda message: core.log_message(vs.MESSAGE_TYPE_INFORMATION, message),
    )
    # MPV reloads this script on every seek. Keep the deadline learned from
    # dropped frames for the life of the player process.
    try:
        guard.budget_scale = max(guard.BUDGET_FLOOR, min(1.0, float(os.environ.get(BUDGET_SCALE_KEY, "1"))))
    except ValueError:
        pass
    remembered_scale = [guard.budget_scale]
    clock = guard.clock
    default_duration = float(1 / fallback.fps) if fallback.fps_num > 0 and fallback.fps_den > 0 else 1 / 48
    guard._trace("loaded", multiplier=multiplier, streams=gpu_streams, queue=guard.queue_frames,
                 fps=float(1 / default_duration), source_originals=bool(source_originals))
    bridge = globals().get("playback_bridge")
    if bridge:
        bridge.attach(guard)
    requests = {}
    requests_lock = Lock()
    errors = []

    def report_error(future):
        error = future.exception()
        if error is not None and not errors:
            errors.append(error)
            core.log_message(vs.MESSAGE_TYPE_WARNING, f"RIFE frame failed; using source frames: {error}")
        return error is None

    # VapourSynth runs Python callbacks one at a time per filter. Issuing RIFE
    # work happens in this non-blocking stage, so every queued frame reaches
    # the GPU at once while the delivery stage below waits on a single frame.
    def issue(n, f):
        if bridge:
            guard.set_speed(bridge.speed())
            presentation = bridge.feedback()
            if presentation is not None:
                guard.observe(*presentation)
        if source_originals and n % multiplier == 0:
            return fallback
        numerator = f.props.get("_DurationNum", 0)
        denominator = f.props.get("_DurationDen", 0)
        duration = numerator / denominator if numerator > 0 and denominator > 0 else default_duration
        kind = guard.issue(n, duration, use_source=not color_conversion_supported(f.props))
        if kind is None:
            return fallback
        issued_at = clock()
        future = interpolated.get_frame_async(n)
        if kind == "race":
            with requests_lock:
                requests[n] = future

        def finished(done, n=n):
            ok = report_error(done)
            if stages and ok and kind == "race" and n % multiplier:
                sample = stages.breakdown(n, multiplier, issued_at, clock())
                if sample:
                    guard.add_stages(sample)
            guard.completed(n, ok)

        future.add_done_callback(finished)
        return fallback

    issued = core.std.FrameEval(fallback, eval=issue, prop_src=fallback, clip_src=[fallback])

    def deliver(n, f):
        with requests_lock:
            request = requests.pop(n, None)
        frame = None
        waited = 0.0
        if request is not None:
            if realtime:
                deadline = guard.deadline(n)
                timeout = 0.0 if deadline is None else max(0.0, deadline - clock())
            else:
                timeout = None
            started = clock()
            try:
                frame = request.result(timeout=timeout)
            except Exception:
                # A late frame keeps computing; its completion callback frees
                # the queue slot. Errors are reported by that callback.
                frame = None
            waited = clock() - started
        guard.delivered(n, frame is not None, waited)
        if guard.budget_scale != remembered_scale[0]:
            remembered_scale[0] = guard.budget_scale
            os.environ[BUDGET_SCALE_KEY] = f"{guard.budget_scale:.4f}"
        return f if frame is None else frame

    return core.std.ModifyFrame(issued, clips=issued, selector=deliver)


def raise_playback_priority():
    """Give real-time playback first claim on the GPU and CPU.

    Inference shares the GPU with every other process. Under the default
    scheduling class a heavy background workload halves RIFE throughput; the
    realtime GPU class lets its bounded per-frame work run ahead of that load.
    The high class is tried where realtime is refused, although CUDA work does
    not measurably benefit from it. The script reloads on every seek; the
    settings belong to the process, so they are applied and reported once.
    """
    if os.name != "nt" or os.environ.get("STREAMEE_RIFE_PRIORITY_APPLIED") == "1":
        return
    os.environ["STREAMEE_RIFE_PRIORITY_APPLIED"] = "1"
    try:
        import ctypes
        from ctypes import wintypes

        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        gdi32 = ctypes.WinDLL("gdi32")
        kernel32.GetCurrentProcess.restype = wintypes.HANDLE
        kernel32.GetPriorityClass.argtypes = [wintypes.HANDLE]
        kernel32.GetPriorityClass.restype = wintypes.DWORD
        kernel32.SetPriorityClass.argtypes = [wintypes.HANDLE, wintypes.DWORD]
        kernel32.SetPriorityClass.restype = wintypes.BOOL
        kernel32.SetProcessInformation.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
        kernel32.SetProcessInformation.restype = wintypes.BOOL
        set_gpu_class = gdi32.D3DKMTSetProcessSchedulingPriorityClass
        set_gpu_class.argtypes = [wintypes.HANDLE, ctypes.c_int]
        set_gpu_class.restype = ctypes.c_long
        process = kernel32.GetCurrentProcess()

        normal_priority_class, above_normal_priority_class = 0x20, 0x8000
        cpu_class = "unchanged"
        if kernel32.GetPriorityClass(process) == normal_priority_class:
            if kernel32.SetPriorityClass(process, above_normal_priority_class):
                cpu_class = "above normal"

        class PowerThrottlingState(ctypes.Structure):
            _fields_ = [("Version", wintypes.ULONG), ("ControlMask", wintypes.ULONG), ("StateMask", wintypes.ULONG)]

        # Opt out of EcoQoS speed and timer throttling while another window
        # has focus. ProcessPowerThrottling = 4; execution speed | timer = 0x5.
        state = PowerThrottlingState(1, 0x5, 0)
        kernel32.SetProcessInformation(process, 4, ctypes.byref(state), ctypes.sizeof(state))

        gpu_class = None
        for name, value in (("realtime", 5), ("high", 4)):
            if set_gpu_class(process, value) == 0:
                gpu_class = name
                break
        core.log_message(
            vs.MESSAGE_TYPE_INFORMATION,
            f"RIFE playback priority: GPU scheduling {gpu_class or 'unchanged'}, CPU {cpu_class}",
        )
    except (AttributeError, OSError) as error:
        core.log_message(vs.MESSAGE_TYPE_WARNING, f"RIFE playback priority unchanged: {error}")


def report_startup_failure(error, directory=None, pid=None, wall_clock=wall_time):
    """Tell Streamee that the RIFE model did not start in this player.

    MPV keeps a filter that failed in its list as a pass-through and does not
    load it again. A temporary TensorRT error (for example "enqueue error"
    while the GPU is busy) would then stop interpolation for the full
    playback. Streamee reads this file and loads the filter again.
    """
    pid = pid or os.getpid()
    directory = directory or os.environ.get("STREAMEE_RIFE_STATE_DIR", tempfile.gettempdir())
    path = os.path.join(directory, f"streamee-rife-{pid}-failed.json")
    temporary = path + ".tmp"
    try:
        with open(temporary, "w", encoding="utf-8") as output:
            json.dump({"pid": pid, "failedAt": wall_clock(), "error": str(error)[:500]}, output)
        os.replace(temporary, path)
    except (OSError, ValueError):
        pass
    return path


def clear_startup_failure(directory=None, pid=None):
    """Remove an earlier failure report after the model starts."""
    pid = pid or os.getpid()
    directory = directory or os.environ.get("STREAMEE_RIFE_STATE_DIR", tempfile.gettempdir())
    try:
        os.remove(os.path.join(directory, f"streamee-rife-{pid}-failed.json"))
    except OSError:
        pass


if realtime_playback:
    raise_playback_priority()
playback_bridge = RifePlaybackBridge() if realtime_playback else None
stage_clock = RifeStageClock() if realtime_playback and RifeStageClock.requested() else None
clip = video_in.std.Trim(length=5_000_000)
source = clip
if stage_clock:
    # Only the RIFE branch is stamped; the source frames stay untouched.
    clip = stage_clock.stamp(clip, "input")
source_format = clip.format.id
source_width = clip.width
source_height = clip.height

processing_width = source_width
processing_height = source_height
external_processing_height = int(processing_mode) if processing_mode in {"1080", "720"} else 0
if external_processing_height and source_height > external_processing_height:
    processing_height = external_processing_height
    processing_width = max(2, round(source_width * processing_height / source_height / 2) * 2)
    clip = clip.resize.Spline36(width=processing_width, height=processing_height)

# RIFE 4.6 can estimate optical flow below full scale while retaining
# full-resolution input, original frames, and generated output. Newer models
# reject scale != 1. Treat cropped 4K cinema sources as 4K while leaving
# 1440p and 3440x1440 ultrawide sources at full motion-analysis scale.
if model_name == "4.6":
    is_4k_family = source_width >= 3500 or source_height >= 1800
    rife_scale = (
        Fraction(1, 2) if scale_setting == "auto" and processing_mode == "auto" and is_4k_family
        else Fraction(1, 1) if scale_setting == "auto"
        else Fraction(scale_setting)
    )
else:
    rife_scale = Fraction(1, 1)

# RIFE 4.6's merge graph requires dimensions aligned to 32 / scale. Preserve
# decimal settings as exact fractions so values such as 0.2 and 0.4 do not
# acquire binary floating-point denominators before vsmlrt validates them.
alignment_fraction = Fraction(32, 1) / rife_scale
if alignment_fraction.denominator != 1:
    raise ValueError(f"Unsupported RIFE scale alignment: {rife_scale}")
alignment = alignment_fraction.numerator


# Border padding preserves the full source image and is removed from the
# generated result. TensorRT specializes one engine for the exact padded input
# shape so fixed-resolution playback does not pay dynamic-shape overhead.
pad_right = (-processing_width) % alignment
pad_bottom = (-processing_height) % alignment
if pad_right or pad_bottom:
    clip = clip.std.AddBorders(right=pad_right, bottom=pad_bottom)

padded_width = processing_width + pad_right
padded_height = processing_height + pad_bottom

# Mark hard cuts before converting to the RGB half-float input expected by RIFE.
clip = clip.misc.SCDetect(threshold=0.12)

matrix_names = {
    int(vs.MATRIX_BT709): "709",
    int(vs.MATRIX_FCC): "fcc",
    int(vs.MATRIX_BT470_BG): "470bg",
    int(vs.MATRIX_ST170_M): "170m",
    int(vs.MATRIX_ST240_M): "240m",
    int(vs.MATRIX_BT2020_NCL): "2020ncl",
    int(vs.MATRIX_BT2020_CL): "2020cl",
    int(vs.MATRIX_CHROMATICITY_DERIVED_NCL): "chromancl",
    int(vs.MATRIX_CHROMATICITY_DERIVED_CL): "chromacl",
    int(vs.MATRIX_ICTCP): "ictcp",
}


def range_name(range_id: int) -> str:
    return "limited" if range_id == int(vs.RANGE_LIMITED) else "full"


def frame_color_properties(props):
    # MPV's bridge uses _ColorSpace; native VapourSynth sources use _Matrix.
    matrix_id = next(
        (int(props[key]) for key in ("_Matrix", "_ColorSpace")
         if key in props and int(props[key]) in matrix_names),
        int(vs.MATRIX_BT709),
    )
    if props.get("_Range") in (0, 1):
        range_id = 1 - int(props["_Range"])
    else:
        range_id = int(props.get("_ColorRange", int(vs.RANGE_LIMITED)))
    if range_id not in (int(vs.RANGE_FULL), int(vs.RANGE_LIMITED)):
        range_id = int(vs.RANGE_LIMITED)
    return matrix_id, range_id


def color_conversion_supported(props):
    matrix_id, _ = frame_color_properties(props)
    transfer = int(props.get("_Transfer", 2))
    primaries = int(props.get("_Primaries", 2))
    if matrix_id == 10:
        return transfer in (14, 15)
    if matrix_id in (12, 13):
        known_primaries = primaries in (1, 4, 5, 6, 7, 8, 9, 10, 11, 12, 22)
        return known_primaries and (matrix_id == 12 or transfer in (1, 4, 5, 6, 7, 8, 13, 14, 15, 16, 18))
    if matrix_id == 14:
        return primaries == 9 and transfer in (16, 18)
    return True


rgb_conversions = {
    (matrix_id, range_id): clip.resize.Bicubic(
        format=vs.RGBH,
        matrix_in_s=matrix_name,
        range_in_s=range_name(range_id),
    )
    for matrix_id, matrix_name in matrix_names.items()
    for range_id in (int(vs.RANGE_FULL), int(vs.RANGE_LIMITED))
}
default_rgb = rgb_conversions[(int(vs.MATRIX_BT709), int(vs.RANGE_LIMITED))]


def select_rgb_conversion(n: int, f: vs.VideoFrame) -> vs.VideoNode:
    del n
    matrix_id, range_id = frame_color_properties(f.props)
    return rgb_conversions.get((matrix_id, range_id), default_rgb)


rgb = core.std.FrameEval(default_rgb, eval=select_rgb_conversion, prop_src=clip)
if stage_clock:
    rgb = stage_clock.stamp(rgb, "rgb")

backend = Backend.TRT(
    device_id=0,
    num_streams=gpu_streams,
    static_shape=True,
    opt_shapes=[padded_width, padded_height],
)
backend.force_fp16 = True
backend.tf32 = True
backend.output_format = 1
backend.use_cuda_graph = True
backend.workspace = None

try:
    smooth = RIFE(
        rgb,
        multi=multiplier,
        scale=rife_scale,
        model=model_number(model_name),
        backend=backend,
        ensemble=False,
        video_player=True,
        _implementation=1,
    )
except Exception as error:
    if realtime_playback:
        report_startup_failure(error)
    raise
else:
    if realtime_playback:
        clear_startup_failure()
if stage_clock:
    smooth = stage_clock.stamp(smooth, "rife")


def converted_output(matrix_name: str, range_name: str) -> vs.VideoNode:
    return smooth.resize.Point(
        format=source_format,
        matrix_s=matrix_name,
        range_s=range_name,
    )


converted = {
    (matrix_id, range_id): converted_output(
        matrix_name,
        "limited" if range_id == int(vs.RANGE_LIMITED) else "full",
    )
    for matrix_id, matrix_name in matrix_names.items()
    for range_id in (int(vs.RANGE_FULL), int(vs.RANGE_LIMITED))
}
default_output = converted[(int(vs.MATRIX_BT709), int(vs.RANGE_LIMITED))]
property_clip = core.std.Interleave([clip] * multiplier)


def select_color_conversion(n: int, f: vs.VideoFrame) -> vs.VideoNode:
    del n
    matrix_id, range_id = frame_color_properties(f.props)
    return converted.get((matrix_id, range_id), default_output)


smooth = core.std.FrameEval(
    default_output,
    eval=select_color_conversion,
    prop_src=property_clip,
)

if pad_right or pad_bottom:
    smooth = smooth.std.CropRel(right=pad_right, bottom=pad_bottom)

if processing_width != source_width or processing_height != source_height:
    smooth = smooth.resize.Spline36(width=source_width, height=source_height)

# With a reduced processing size the generated frames are upscaled. Exact
# original frames between them would make the sharpness pulse, so that mode
# keeps the originals from the same branch.
native_processing = processing_width == source_width and processing_height == source_height
guard_playback(
    source, smooth, multiplier, gpu_streams, queue_frames, realtime_playback,
    source_originals=native_processing, stages=stage_clock,
).set_output()
