"""RIFE frame generation using Streamee's optional managed runtime."""

import os
import json
import re
import shutil
import sys
import tempfile
from collections import deque
from concurrent.futures import wait as futures_wait
from fractions import Fraction
from threading import Lock
from time import monotonic, time as wall_time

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
    queue_frames = 4 * gpu_streams if model_name == "4.6" and processing_mode == "auto" else 4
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
    """Schedule RIFE work against playback deadlines.

    MPV keeps a bounded number of output requests in flight. Each frame may wait
    for RIFE only until that queue would run dry; a late frame is replaced by
    its source frame at once, so a busy GPU costs cadence instead of stalling
    the picture. Repeated misses switch to source cadence. Background probes
    then measure whether RIFE meets its deadlines again before it is shown.
    """

    MISS_WINDOW = 1.0
    MISS_LIMIT = 2
    TRIAL_SECONDS = 0.5
    TRIAL_FRAMES = 6
    HEALTHY_RESET = 5.0

    def __init__(self, multiplier, gpu_streams, queue_frames=4, clock=monotonic, report=None):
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
        self.misses = deque()
        self.retry_at = 0.0
        self.retry_delay = 2.0
        self.healthy_since = None
        self.trial_started = None
        self.trial_frames = 0
        self.trial_is_recovery = False
        self.original_frames = 0
        self.generated_frames = 0
        self.fallback_frames = 0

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
        # ahead of it. Keep one frame of margin for delivery to the renderer.
        wall = duration / self.speed
        return max(0.75 * wall, (self.queue_frames - 1) * wall)

    def set_speed(self, speed):
        speed = max(0.01, min(100.0, float(speed)))
        with self.lock:
            if abs(speed - self.speed) < 0.0001:
                return
            self.speed = speed
            self.misses.clear()
            if self.state == "fallback":
                # Capacity that failed at one rate may suffice at another.
                self.retry_at = self.clock()

    def _begin_trial(self, recovery):
        self.state = "trial"
        self.trial_started = None
        self.trial_frames = 0
        self.trial_is_recovery = recovery

    def _overloaded(self, now):
        if self.state != "fallback":
            self.report("RIFE missed playback deadlines; using source frames")
        self.state = "fallback"
        self.misses.clear()
        self.healthy_since = None
        self.retry_at = now + self.retry_delay
        self.retry_delay = min(15.0, self.retry_delay * 2)

    def _miss(self, now):
        self.misses.append(now)
        while self.misses and now - self.misses[0] > self.MISS_WINDOW:
            self.misses.popleft()
        if len(self.misses) >= self.MISS_LIMIT:
            self._overloaded(now)

    def issue(self, n, duration, use_source=False):
        """Return "race", "shadow", or None for frame n's RIFE request."""
        with self.lock:
            now = self.clock()
            self.color_bypass = bool(use_source)
            if use_source:
                return None
            if self.state == "fallback" and now >= self.retry_at and not self.inflight:
                # Old inference must drain before a probe can measure capacity.
                self._begin_trial(recovery=True)
            if self.state == "fallback":
                return None
            if len(self.inflight) >= self.queue_frames:
                # The GPU still owes a full queue of earlier frames; adding
                # work would only lengthen the backlog.
                if self.state == "trial":
                    self._overloaded(now)
                elif self.warm and not any(item[3] for item in self.inflight.values()):
                    self._miss(now)
                return None
            shadow = self.state == "trial"
            cold = not self.warm
            self.inflight[n] = (now, duration, shadow, cold)
            if not shadow:
                self.awaiting[n] = (now, duration, cold)
            return "shadow" if shadow else "race"

    def deadline(self, n, input_ready=None):
        """Return the latest time frame n may wait for RIFE, or None to not wait."""
        with self.lock:
            item = self.awaiting.get(n)
            # Inference queued behind engine initialization cannot finish in
            # time; show its source frame instead of waiting for the deadline.
            if item is None or self.state != "interpolating" or item[2]:
                return None
            issued_at, duration, _ = item
            # Late decoder or network input delays both branches equally.
            origin = issued_at if input_ready is None else max(issued_at, input_ready)
            return origin + self.budget(duration)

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
            if not shadow or self.state != "trial":
                return
            if self.trial_started is None:
                # The first probe after an idle period includes GPU clock
                # ramp-up; measure the frames that follow it.
                self.trial_started = now
                return
            if not ok or now - issued_at > self.budget(duration):
                self._overloaded(now)
                return
            self.trial_frames += 1
            if self.trial_frames >= self.TRIAL_FRAMES and now - self.trial_started >= self.TRIAL_SECONDS:
                self.state = "interpolating"
                self.misses.clear()
                self.healthy_since = now
                if self.trial_is_recovery:
                    self.report("RIFE recovered; resuming interpolation")

    def delivered(self, n, interpolated):
        """Record whether frame n was shown from RIFE or from the source."""
        with self.lock:
            now = self.clock()
            item = self.awaiting.pop(n, None)
            if n % self.multiplier == 0:
                self.original_frames += 1
            elif interpolated:
                self.generated_frames += 1
            else:
                self.fallback_frames += 1
            if item is None or self.state != "interpolating":
                return
            if interpolated:
                if self.healthy_since is not None and now - self.healthy_since >= self.HEALTHY_RESET:
                    self.retry_delay = 2.0
            elif not item[2]:
                self._miss(now)


class RifePlaybackBridge:
    """Exchange bounded playback telemetry with Streamee's MPV controller."""

    def __init__(self, directory=None, pid=None, clock=monotonic, wall_clock=wall_time):
        self.pid = pid or os.getpid()
        self.directory = directory or os.environ.get("STREAMEE_RIFE_STATE_DIR", tempfile.gettempdir())
        self.status_path = os.path.join(self.directory, f"streamee-rife-{self.pid}-status.json")
        self.control_path = os.path.join(self.directory, f"streamee-rife-{self.pid}-control.json")
        self.clock, self.wall_clock = clock, wall_clock
        self.last_read = self.last_write = None
        self.last_attempt = None
        self.last_counts = (0, 0)
        self.current_speed = 1.0
        self.lock = Lock()

    def speed(self):
        with self.lock:
            now = self.clock()
            if self.last_read is None or now - self.last_read >= 0.25:
                self.last_read = now
                try:
                    with open(self.control_path, encoding="utf-8") as source:
                        control = json.load(source)
                    speed = float(control["speed"])
                    age = self.wall_clock() - float(control["updatedAt"])
                    if control.get("pid") == self.pid and 0 <= age <= 5 and 0.01 <= speed <= 100:
                        self.current_speed = speed
                except (OSError, ValueError, KeyError, TypeError):
                    pass
            return self.current_speed

    def publish(self, guard):
        with self.lock:
            now = self.clock()
            if self.last_attempt is not None and now - self.last_attempt < 0.5:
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


RIFE_INPUT_WAIT = 2.0


def guard_playback(source, interpolated, multiplier, gpu_streams, queue_frames=4, realtime=True):
    # Interleave divides each source frame's duration by the multiplier. Both
    # branches therefore have identical timestamps, including variable-rate
    # input. The fallback retains the original pixels and color properties.
    fallback = core.std.Interleave([source] * multiplier)
    guard = RifePlaybackGuard(
        multiplier,
        gpu_streams,
        queue_frames,
        report=lambda message: core.log_message(vs.MESSAGE_TYPE_INFORMATION, message),
    )
    clock = guard.clock
    bridge = globals().get("playback_bridge")
    if bridge:
        bridge.publish(guard)
    default_duration = float(1 / fallback.fps) if fallback.fps_num > 0 and fallback.fps_den > 0 else 1 / 48
    last_input = source.num_frames - 1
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
        numerator = f.props.get("_DurationNum", 0)
        denominator = f.props.get("_DurationDen", 0)
        duration = numerator / denominator if numerator > 0 and denominator > 0 else default_duration
        kind = guard.issue(n, duration, use_source=not color_conversion_supported(f.props))
        if kind is None:
            return fallback
        future = interpolated.get_frame_async(n)
        if kind == "race":
            ready = []
            next_input = source.get_frame_async(min(n // multiplier + 1, last_input))
            next_input.add_done_callback(lambda _, ready=ready: ready.append(clock()))
            with requests_lock:
                requests[n] = (future, next_input, ready)
        future.add_done_callback(lambda done, n=n: guard.completed(n, report_error(done)))
        return fallback

    issued = core.std.FrameEval(fallback, eval=issue, prop_src=fallback, clip_src=[fallback])

    def deliver(n, f):
        with requests_lock:
            request = requests.pop(n, None)
        frame = None
        if request is not None:
            future, next_input, ready = request
            if realtime:
                if not next_input.done():
                    futures_wait([next_input], timeout=RIFE_INPUT_WAIT)
                deadline = guard.deadline(n, ready[0] if ready else clock())
                timeout = 0.0 if deadline is None else max(0.0, deadline - clock())
            else:
                timeout = None
            try:
                frame = future.result(timeout=timeout)
            except Exception:
                # A late frame keeps computing; its completion callback frees
                # the queue slot. Errors are reported by that callback.
                frame = None
        guard.delivered(n, frame is not None)
        if bridge:
            bridge.publish(guard)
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


if realtime_playback:
    raise_playback_priority()
playback_bridge = RifePlaybackBridge() if realtime_playback else None
clip = video_in.std.Trim(length=5_000_000)
source = clip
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

guard_playback(source, smooth, multiplier, gpu_streams, queue_frames, realtime_playback).set_output()
