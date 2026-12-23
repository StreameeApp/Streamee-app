"""Exercise the playback guard without loading a TensorRT model."""

import ast
import json
import os
import tempfile
import threading
import time
import weakref
from pathlib import Path
from collections import deque
from concurrent.futures import wait as futures_wait
from threading import Lock
import unittest
from types import SimpleNamespace


SCRIPT = Path(__file__).resolve().parents[1] / "mpv/scripts/streamee_rife.py"


class Clock:
    now = 0.0

    def __call__(self):
        return self.now


def load_guard(clock, core=None, vs=None):
    tree = ast.parse(SCRIPT.read_text(encoding="utf-8"))
    names = {"RifePlaybackGuard", "RifeStageClock", "guard_playback", "frame_color_properties",
             "color_conversion_supported"}
    definitions = [
        node for node in tree.body
        if (isinstance(node, (ast.ClassDef, ast.FunctionDef)) and node.name in names)
        or (isinstance(node, ast.Assign) and any(getattr(target, "id", None) in {"BUDGET_SCALE_KEY"} for target in node.targets))
    ]
    assert len(definitions) == 6
    namespace = {"os": os, "tempfile": tempfile, "Lock": Lock, "deque": deque, "futures_wait": futures_wait,
                 "perf_counter": clock,
                 "core": core, "vs": vs, "matrix_names": dict.fromkeys((1, 4, 5, 6, 7, 9, 10, 12, 13, 14))}
    exec(compile(ast.Module(body=definitions, type_ignores=[]), str(SCRIPT), "exec"), namespace)
    return namespace


DURATION = 1 / 48


class PlaybackGuardTests(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()
        self.guard_type = load_guard(self.clock)["RifePlaybackGuard"]

    def play(self, guard, start, count, latency, duration=DURATION):
        """Issue, complete and deliver frames at the playback rate."""
        shown = []
        for n in range(start, start + count):
            self.clock.now += duration / guard.speed
            kind = guard.issue(n, duration)
            if kind is None:
                guard.delivered(n, False)
                shown.append(False)
                continue
            deadline = guard.deadline(n)
            delay = latency(n) if callable(latency) else latency
            self.clock.now += delay
            on_time = deadline is not None and self.clock.now <= deadline
            guard.completed(n)
            if kind == "race":
                guard.delivered(n, on_time)
                shown.append(on_time)
            self.clock.now -= delay
        return shown

    def warm_guard(self, multiplier=2, queue_frames=8, **options):
        guard = self.guard_type(multiplier, 2, queue_frames, **options)
        shown = self.play(guard, 0, 48, 0.02)
        self.assertFalse(any(shown[:2]), "frames queued behind engine initialization show source frames")
        self.assertTrue(all(shown[2:]))
        self.assertEqual(guard.snapshot()["mode"], "interpolating")
        guard.observe(0)
        return guard

    def overload(self, guard, start=48):
        """RIFE falls behind until the guard bypasses it; return the next frame."""
        n = start
        while guard.state != "fallback":
            self.assertLess(n, start + 400, "RIFE that stays too slow must be bypassed")
            self.play(guard, n, 2, 0.5)
            n += 2
        return n

    def recover(self, guard, n, latency=0.02):
        """Run the probes until interpolation resumes; return the next frame."""
        self.clock.now = guard.retry_at + 0.01
        for n in range(n, n + 1200):
            if guard.state == "interpolating":
                break
            self.play(guard, n, 1, latency)
        self.assertEqual(guard.state, "interpolating")
        return n

    def drops(self, guard, count):
        guard.observe(guard.presented_drops + count)

    def events(self, guard, name):
        return [event for event in guard.drain_events() if event.startswith(name + " ")]

    def field(self, event, key):
        return next(part.split("=", 1)[1] for part in event.split() if part.startswith(key + "="))

    # Normal playback

    def test_healthy_playback_shows_every_interpolated_frame(self):
        for multiplier in (2, 3):
            for queue in (4, 8):
                guard = self.guard_type(multiplier, 2, queue)
                shown = self.play(guard, 0, 300, 0.02, duration=1 / (24 * multiplier))
                self.assertTrue(all(shown[multiplier:]))
                self.assertEqual(guard.state, "interpolating")
                self.assertFalse(guard.inflight)

    def test_deadline_is_the_queue_depth_less_the_margin_mpv_needs(self):
        guard = self.guard_type(2, 2, 8)
        self.assertAlmostEqual(guard.budget(DURATION), 6 * DURATION)
        guard.set_speed(2.0)
        self.assertAlmostEqual(guard.budget(DURATION), 3 * DURATION)
        self.assertAlmostEqual(self.guard_type(2, 1, 1).budget(DURATION), 0.75 * DURATION)
        # Measured: with a queue of 12, MPV drops frames that take 210 ms or more.
        measured = self.guard_type(2, 2, 12)
        self.assertLess(measured.budget(DURATION), 0.210)
        self.assertGreater(measured.budget(DURATION), 0.200)

    def test_deadline_counts_from_the_request(self):
        guard = self.warm_guard()
        self.assertEqual(guard.issue(48, DURATION), "race")
        issued = self.clock.now
        self.clock.now += 2.0  # Late input makes the interpolated frame late, not its source.
        self.assertAlmostEqual(guard.deadline(48), issued + guard.budget(DURATION))

    def test_cold_start_lateness_does_not_disable_interpolation(self):
        guard = self.guard_type(2, 2, 8)
        for n in range(2):
            self.assertEqual(guard.issue(n, DURATION), "race")
        for n in range(2, 8):
            self.assertIsNone(guard.issue(n, DURATION), "one request per stream warms the engine")
        self.assertEqual(guard.snapshot()["mode"], "trial")
        self.assertIsNone(guard.deadline(1), "cold inference must not delay the picture")
        self.clock.now += 0.2
        for n in range(8):
            guard.delivered(n, False)
        guard.completed(0)
        self.assertFalse(guard.warm, "original slots do not prove TensorRT is initialized")
        self.assertEqual(guard.issue(8, DURATION), "race", "a finished warm-up request frees its slot")
        self.assertIsNone(guard.issue(9, DURATION))
        self.clock.now += 1.6
        guard.completed(1)
        guard.completed(8)
        guard.delivered(8, False)
        self.assertEqual(guard.state, "interpolating")
        self.assertTrue(all(self.play(guard, 9, 48, 0.02)))
        self.assertEqual(guard.snapshot()["mode"], "interpolating")

    def test_out_of_order_completion_and_variable_durations(self):
        guard = self.warm_guard()
        order = [55, 51, 48, 53, 49, 54, 50, 52]
        for n in order:
            self.assertEqual(guard.issue(n, 0.5 if n == 48 else DURATION), "race")
        self.clock.now += 0.01
        for n in reversed(order):
            guard.completed(n)
        for n in sorted(order):
            self.assertLessEqual(self.clock.now, guard.deadline(n))
            guard.delivered(n, True)
        self.assertEqual(guard.state, "interpolating")
        self.assertFalse(guard.inflight or guard.awaiting)

    def test_color_bypass_is_reported_and_clears_with_supported_frames(self):
        guard = self.warm_guard()
        self.assertIsNone(guard.issue(48, DURATION, use_source=True))
        snapshot = guard.snapshot()
        self.assertEqual((snapshot["mode"], snapshot["fallbackReason"]), ("fallback", "color-metadata"))
        self.assertEqual(guard.issue(49, DURATION), "race")
        self.assertEqual(guard.snapshot()["mode"], "interpolating")

    def test_pause_does_not_look_like_overload(self):
        guard = self.warm_guard()
        n = 48
        for _ in range(30):
            self.clock.now += 30.0
            self.assertTrue(all(self.play(guard, n, 2, 0.02)))
            n += 2
        self.assertEqual(guard.state, "interpolating")

    # Bypass when RIFE is too slow

    def test_rife_that_stays_too_slow_is_bypassed(self):
        guard = self.warm_guard()
        started = self.clock.now
        n = self.overload(guard)
        self.assertGreaterEqual(self.clock.now - started, 0.5, "a blip is not enough")
        self.assertLess(self.clock.now - started, 2.0, "source cadence must return quickly")
        self.assertEqual(guard.snapshot()["fallbackReason"], "processing")
        bypass = self.events(guard, "bypass")
        self.assertEqual([self.field(event, "reason") for event in bypass], ["rife-late"])
        for n in range(n, n + 40):
            self.clock.now += DURATION
            self.assertIsNone(guard.issue(n, DURATION), "the probes start after the overload settled")
            self.assertIsNone(guard.deadline(n))
            guard.delivered(n, False)

    def test_isolated_late_frames_keep_interpolation(self):
        guard = self.warm_guard()
        n = 48
        for _ in range(5):
            self.assertEqual(guard.issue(n, DURATION), "race")
            self.clock.now += 0.3
            guard.completed(n)
            guard.delivered(n, False)
            self.assertTrue(all(self.play(guard, n + 1, 60, 0.02)))
            n += 61
        self.assertEqual(guard.state, "interpolating")

    def test_a_short_slow_spell_keeps_interpolation(self):
        guard = self.warm_guard()
        self.assertFalse(any(self.play(guard, 49, 24, 0.5)[::2]), "late frames show their source frames")
        self.assertEqual(guard.state, "interpolating", "half a second of late frames is a blip")
        self.assertTrue(all(self.play(guard, 73, 480, 0.02)), "fast frames are shown at once")
        self.assertEqual(guard.state, "interpolating")

    def test_a_minority_of_late_frames_keeps_interpolation(self):
        guard = self.warm_guard()
        # Every third generated frame is late for ten seconds.
        self.play(guard, 48, 480, lambda n: 0.5 if n % 6 == 1 else 0.02)
        self.assertEqual(guard.state, "interpolating")
        self.assertFalse(self.events(guard, "bypass"))

    def test_a_full_gpu_backlog_shows_source_frames_and_is_bypassed_only_if_it_stays(self):
        guard = self.warm_guard(queue_frames=4)
        for n in range(48, 52):
            self.assertEqual(guard.issue(n, DURATION), "race")
        for n in range(52, 60):
            self.clock.now += DURATION
            self.assertIsNone(guard.issue(n, DURATION), "a full backlog adds no work")
        self.assertEqual(guard.state, "interpolating", "a short backlog is a blip")
        for n in range(60, 160):
            self.clock.now += DURATION
            self.assertIsNone(guard.issue(n, DURATION))
            if guard.state == "fallback":
                break
        self.assertEqual(guard.state, "fallback", "RIFE that never frees its queue is too slow")

    def test_slow_playback_extends_and_fast_playback_shortens_the_deadline(self):
        guard = self.warm_guard()
        guard.set_speed(0.5)
        self.assertTrue(all(self.play(guard, 48, 120, 0.2)))
        guard.set_speed(2.0)
        self.assertFalse(any(self.play(guard, 201, 24, 0.2)[::2]))
        self.assertEqual(guard.state, "interpolating")
        self.play(guard, 225, 200, 0.2)
        self.assertNotEqual(guard.state, "interpolating", "RIFE cannot follow double speed")
        self.assertEqual(self.field(self.events(guard, "bypass")[0], "reason"), "rife-late")

    # MPV feedback

    def test_a_single_burst_of_mpv_drops_changes_nothing(self):
        guard = self.warm_guard()
        self.play(guard, 48, 48, 0.02)
        self.drops(guard, 1)
        self.clock.now += 0.3
        self.drops(guard, 3)
        self.clock.now += 0.3
        self.drops(guard, 2)
        self.assertEqual(guard.state, "interpolating", "a burst on an idle system is not an overload")
        self.assertEqual(guard.budget_scale, 1.0, "a tighter deadline only makes on-time frames late")
        self.assertFalse(self.events(guard, "deadline-tightened"))

    def test_a_burst_that_returns_tightens_the_deadline(self):
        guard = self.warm_guard()
        self.play(guard, 48, 48, 0.02)
        self.drops(guard, 2)
        self.play(guard, 96, 240, 0.02)
        self.drops(guard, 2)  # Five seconds later: the drops are not a single event.
        self.assertEqual(guard.state, "interpolating")
        self.assertAlmostEqual(guard.budget(DURATION), 6 * DURATION * guard.BUDGET_STEP)
        self.play(guard, 336, 48 * 15, 0.02)
        self.drops(guard, 2)  # After 15 clean seconds a burst is a new single event.
        self.assertEqual(len(self.events(guard, "deadline-tightened")), 1)

    def test_an_overload_that_starts_is_bypassed_at_once(self):
        guard = self.warm_guard()
        self.play(guard, 48, 96, 0.02)
        started = self.clock.now
        self.play(guard, 144, 12, 0.5)
        self.assertEqual(guard.state, "interpolating", "a quarter second of late frames is a blip")
        self.drops(guard, 4)
        self.assertEqual(guard.state, "interpolating", "an idle system drops this many too")
        self.drops(guard, 6)
        self.assertEqual(guard.state, "fallback", "many drops and late frames in one second")
        self.assertLess(self.clock.now - started, 0.5)
        self.assertEqual(self.field(self.events(guard, "bypass")[0], "reason"), "overload")

    def test_late_frames_after_a_surge_of_drops_are_bypassed_at_once(self):
        guard = self.warm_guard()
        self.play(guard, 48, 96, 0.02)
        self.drops(guard, 10)
        self.assertEqual(guard.state, "interpolating", "RIFE is on time so far")
        self.play(guard, 144, 10, 0.5)
        self.assertEqual(guard.state, "fallback")
        self.assertEqual(self.field(self.events(guard, "bypass")[0], "reason"), "overload")

    def test_a_stalled_video_output_keeps_interpolation(self):
        guard = self.warm_guard()
        n = 48
        # A moved window: MPV drops many frames, but RIFE delivers on time.
        for _ in range(3):
            self.assertTrue(all(self.play(guard, n, 5, 0.02)))
            n += 5
            self.drops(guard, 6)
        self.assertEqual(guard.state, "interpolating")
        self.assertTrue(all(self.play(guard, n, 480, 0.02)))
        self.assertEqual((guard.state, guard.budget_scale), ("interpolating", 1.0))

    def test_the_drop_pattern_of_an_idle_system_keeps_interpolation(self):
        guard = self.warm_guard()
        n = 48
        # Measured with no competing load: a burst of up to four drops within
        # a second about every 30 s, and single drops in between.
        for _ in range(10):
            for frames, dropped in ((1440, 1), (24, 1), (10, 2), (240, 1)):
                self.assertTrue(all(self.play(guard, n, frames, 0.02)))
                n += frames
                self.drops(guard, dropped)
                self.assertEqual(guard.state, "interpolating")
            self.assertEqual(guard.budget_scale, 1.0)
        decisions = [event for event in guard.drain_events() if not event.startswith("mpv-drop ")]
        self.assertFalse(decisions, "an idle system causes no guard decision at all")

    def test_mpv_drops_that_continue_are_bypassed(self):
        guard = self.warm_guard()
        n = 48
        for second in range(3):
            self.assertEqual(guard.state, "interpolating")
            self.assertTrue(all(self.play(guard, n, 50, 0.02)), "RIFE itself is on time")
            n += 50
            self.drops(guard, 2)
        self.assertEqual(guard.state, "fallback")
        self.assertEqual(self.field(self.events(guard, "bypass")[0], "reason"), "mpv-drops")

    def test_a_dropped_frame_is_traced_with_the_timing_before_it(self):
        guard = self.warm_guard()
        guard.take_timing()
        # One generated frame is slow but still inside its deadline.
        self.assertTrue(all(self.play(guard, 48, 96, lambda n: 0.12 if n == 141 else 0.02)))
        self.drops(guard, 2)
        self.clock.now += 0.1
        self.drops(guard, 1)  # The same burst is traced once.
        traced = self.events(guard, "mpv-drop")
        self.assertEqual(len(traced), 1)
        self.assertEqual([self.field(traced[0], key) for key in ("drops", "late", "rife_ms", "shown_ms", "gap_ms")],
                         ["2", "0", "120", "120", "121"])
        rife, shown, wait, gap = guard.take_timing()
        self.assertEqual((len(rife), len(shown)), (48, 48), "generated frames only")
        self.assertAlmostEqual(max(rife), 0.12)
        self.assertAlmostEqual(gap, DURATION + 0.1)
        self.assertEqual(guard.take_timing(), ([], [], 0.0, 0.0), "each statistics line starts again")

    def test_the_stage_profile_splits_the_time_of_a_generated_frame(self):
        stage_clock = load_guard(self.clock)["RifeStageClock"](clock=self.clock)
        # Frame 11 of a 2x clip needs source frames 5 and 6. Requested at
        # 10.000: input 6 arrives 5 ms later, RGB after 12 ms more, RIFE after
        # 80 ms more, and the YUV result 13 ms after that.
        stage_clock.times["input"][6] = 10.005
        stage_clock.times["rgb"][6] = 10.017
        stage_clock.times["rife"][11] = 10.097
        sample = stage_clock.breakdown(11, 2, 10.0, 10.110)
        for measured, expected in zip(sample, (0.005, 0.012, 0.080, 0.013)):
            self.assertAlmostEqual(measured, expected)
        # Input that was ready before the request costs the frame nothing.
        stage_clock.times["input"][8] = 9.0
        stage_clock.times["rgb"][8] = 9.5
        stage_clock.times["rife"][15] = 10.050
        sample = stage_clock.breakdown(15, 2, 10.0, 10.060)
        for measured, expected in zip(sample, (0.0, 0.0, 0.050, 0.010)):
            self.assertAlmostEqual(measured, expected)
        self.assertIsNone(stage_clock.breakdown(21, 2, 10.0, 10.1), "a frame without stamps gives no sample")
        self.assertFalse(stage_clock.requested(tempfile.gettempdir() + "/no-such-streamee-directory"))
        guard = self.warm_guard()
        guard.add_stages(sample)
        self.assertEqual(guard.take_stages(), [(0, *sample)])
        self.assertEqual(guard.take_stages(), [])

    def test_one_large_drop_report_is_one_stall(self):
        guard = self.warm_guard()
        self.play(guard, 48, 48, 0.02)
        self.drops(guard, 200)  # A seek or a moved window.
        self.assertEqual(guard.state, "interpolating")
        self.assertTrue(all(self.play(guard, 96, 480, 0.02)))
        self.assertEqual(guard.state, "interpolating")

    def test_drops_before_warm_up_or_during_a_bypass_are_ignored(self):
        guard = self.guard_type(2, 2, 8)
        guard.observe(0)
        for second in range(5):
            self.clock.now += 1.0
            self.drops(guard, 40)
        self.assertEqual(guard.state, "interpolating")
        self.assertEqual(guard.budget_scale, 1.0)
        guard = self.warm_guard()
        n = self.overload(guard)
        retry_at = guard.retry_at
        for second in range(5):
            self.drops(guard, 40)
        self.assertEqual((guard.budget_scale, guard.retry_at), (1.0, retry_at), "bypass drops are not RIFE's")

    def test_counter_reset_after_reload_is_a_new_baseline(self):
        guard = self.warm_guard()
        guard.presented_drops = 300
        guard.observe(2)
        guard.observe(2)
        self.assertEqual(guard.state, "interpolating")
        self.assertEqual(guard.budget_scale, 1.0)

    def test_av_offset_that_stays_is_bypassed(self):
        guard = self.warm_guard()
        guard.observe(0, avsync=0.02)
        guard.observe(0, avsync=-0.25)
        self.assertEqual(guard.state, "interpolating", "one A/V sample is jitter")
        self.clock.now += 0.6
        guard.observe(0, avsync=0.2)
        self.assertEqual(guard.state, "interpolating")
        self.clock.now += 0.6
        guard.observe(0, avsync=-0.25)
        self.assertEqual(guard.state, "fallback")
        self.assertEqual(self.field(self.events(guard, "bypass")[0], "reason"), "av-offset")

    def test_brief_av_offset_spikes_are_tolerated(self):
        guard = self.warm_guard()
        for _ in range(20):
            guard.observe(0, avsync=0.3)
            self.clock.now += 0.6
            guard.observe(0, avsync=0.01)
            self.clock.now += 0.3
        self.assertEqual(guard.state, "interpolating")

    def test_frames_already_queued_stop_waiting_once_bypassed(self):
        guard = self.warm_guard()
        for n in range(100, 104):
            self.assertEqual(guard.issue(n, DURATION), "race")
        guard.observe(0, avsync=0.5)
        self.clock.now += 1.1
        guard.observe(0, avsync=0.5)
        self.assertEqual(guard.state, "fallback")
        self.assertIsNone(guard.deadline(102))

    # The deadline

    def test_late_frames_relax_a_tightened_deadline_while_mpv_is_clean(self):
        guard = self.warm_guard()
        n = 48
        for _ in range(3):
            self.play(guard, n, 240, 0.02)
            n += 240
            self.drops(guard, 2)
        tightened = guard.budget_scale
        self.assertAlmostEqual(tightened, guard.BUDGET_STEP ** 2, msg="the first burst changes nothing")
        self.play(guard, n, 150, 0.02)  # MPV is clean again.
        n += 150
        # RIFE needs 0.1 s: inside the nominal deadline, outside the tightened one.
        self.assertLess(guard.budget(DURATION), 0.1)
        self.play(guard, n, 480, 0.1)
        n += 480
        self.assertEqual(guard.state, "interpolating", "a deadline that is too short is not an overload")
        self.assertGreater(guard.budget(DURATION), 0.1)
        self.assertTrue(all(self.play(guard, n, 48, 0.1)))
        self.assertFalse(self.events(guard, "bypass"))

    def test_clean_playback_restores_a_tightened_deadline(self):
        guard = self.warm_guard()
        self.play(guard, 48, 60, 0.02)
        self.drops(guard, 3)
        self.play(guard, 108, 96, 0.02)
        self.drops(guard, 3)
        self.assertLess(guard.budget_scale, 1.0)
        self.play(guard, 204, 48 * 40, 0.02)
        self.assertEqual(guard.budget_scale, 1.0)

    def test_late_frames_at_a_tight_deadline_are_bypassed_while_mpv_drops(self):
        guard = self.warm_guard()
        n = 48
        for _ in range(2):
            self.play(guard, n, 96, 0.02)
            n += 96
            self.drops(guard, 2)
        self.assertLess(guard.budget(DURATION), 0.12)
        # RIFE needs 0.12 s: inside the full deadline, outside the tightened
        # one. MPV still drops a frame now and then, so a relaxed deadline
        # would only add drops.
        for _ in range(8):
            self.play(guard, n, 24, 0.12)
            n += 24
            if guard.state != "interpolating":
                break
            self.drops(guard, 1)
        self.assertNotEqual(guard.state, "interpolating")
        self.assertEqual(self.field(self.events(guard, "bypass")[0], "reason"), "rife-late")
        self.assertLess(guard.budget_scale, 1.0)

    # Recovery

    def test_probes_warm_the_gpu_then_measure_without_showing_frames(self):
        messages = []
        guard = self.warm_guard(multiplier=3, report=messages.append)
        n = self.overload(guard)
        self.assertEqual(len(messages), 1)
        self.clock.now = guard.retry_at + 0.01
        for probe in range(2):
            self.assertEqual(guard.issue(n + probe, 1 / 72), "shadow")
            self.assertIsNone(guard.deadline(n + probe), "a probe must never delay the picture")
        self.assertIsNone(guard.issue(n + 2, 1 / 72), "the warm-up sends one request per stream")
        self.assertEqual(guard.snapshot()["mode"], "trial")
        guard.completed(n)
        guard.completed(n + 1)
        shown = self.play(guard, n + 3, 200, 0.03, duration=1 / 72)
        self.assertFalse(any(shown), "probes are never shown")
        self.assertEqual(guard.state, "trial", "one clean second is not enough")
        self.play(guard, n + 203, 110, 0.03, duration=1 / 72)
        self.assertEqual(guard.state, "interpolating")
        self.assertEqual(len(messages), 2)
        self.assertEqual(len(self.events(guard, "resumed")), 1)
        self.assertTrue(all(self.play(guard, n + 320, 48, 0.03, duration=1 / 72)))

    def test_free_capacity_is_used_within_seconds(self):
        guard = self.warm_guard()
        n = self.overload(guard)
        self.clock.now = guard.retry_at + 0.01
        # The load stays for 30 s. The probes never stop and stay late.
        self.play(guard, n, 48 * 30, 0.5)
        n += 48 * 30
        self.assertEqual(guard.state, "trial")
        events = guard.drain_events()
        self.assertFalse([event for event in events if event.startswith("probes-paused")])
        self.assertGreaterEqual(len([event for event in events if event.startswith("probing ")]), 4)
        freed = self.clock.now
        while guard.state != "interpolating":
            self.play(guard, n, 1, 0.02)
            n += 1
            self.assertLess(self.clock.now - freed, 3.6, "three clean seconds are enough")
        self.assertGreater(self.clock.now - freed, 2.5)
        self.assertTrue(all(self.play(guard, n, 96, 0.02)))

    def test_one_clean_second_under_load_does_not_resume(self):
        guard = self.warm_guard()
        n = self.overload(guard)
        self.clock.now = guard.retry_at + 0.01
        for _ in range(10):
            self.play(guard, n, 96, 0.5)
            self.play(guard, n + 96, 48, 0.02)  # Measured: single seconds look clean by chance.
            n += 144
            self.assertEqual(guard.state, "trial")
        self.assertFalse(self.events(guard, "resumed"))

    def test_slow_probes_during_the_warm_up_are_ignored(self):
        guard = self.warm_guard()
        n = self.overload(guard)
        self.clock.now = guard.retry_at + 0.01
        self.play(guard, n, 40, 0.5)  # An idle GPU needs time to ramp up.
        self.assertEqual(guard.state, "trial")
        self.play(guard, n + 40, 160, 0.02)
        self.assertEqual(guard.state, "interpolating")

    def test_a_few_late_probes_do_not_block_recovery(self):
        guard = self.warm_guard()
        n = self.overload(guard)
        self.clock.now = guard.retry_at + 0.01
        self.play(guard, n, 200, lambda n: 0.5 if n % 16 == 0 else 0.02)
        self.assertEqual(guard.state, "interpolating")

    def test_probes_that_never_complete_never_resume(self):
        guard = self.warm_guard()
        n = self.overload(guard)
        self.clock.now = guard.retry_at + 0.01
        for n in range(n, n + 480):
            self.clock.now += DURATION
            guard.issue(n, DURATION)
        self.assertEqual(guard.state, "trial")
        self.assertLessEqual(len(guard.inflight), 8, "stuck probes must not pile up work")

    def test_mpv_drops_during_the_probes_pause_them(self):
        guard = self.warm_guard()
        n = self.overload(guard)
        for retry in ("2.000", "4.000", "6.000", "6.000"):
            self.clock.now = guard.retry_at + 0.01
            self.play(guard, n, 60, 0.02)
            n += 60
            self.assertEqual(guard.state, "trial")
            self.drops(guard, 1)
            self.assertEqual(guard.state, "trial", "one drop is not a burst")
            self.clock.now += 2.0
            self.drops(guard, 2)
            self.assertEqual(guard.state, "fallback", "source frames must stay smooth")
            paused = self.events(guard, "probes-paused")
            self.assertEqual([(self.field(event, "reason"), self.field(event, "retry")) for event in paused],
                             [("mpv-drops", retry)])
        n = self.recover(guard, n)
        self.assertEqual(guard.retry_delay, 6.0)
        self.play(guard, n, 400, 0.02)
        self.assertEqual(guard.retry_delay, 2.0, "sustained health resets the pause")

    def test_failed_inference_pauses_the_probes(self):
        guard = self.warm_guard()
        n = self.overload(guard)
        self.clock.now = guard.retry_at + 0.01
        self.assertEqual(guard.issue(n, DURATION), "shadow")
        guard.completed(n, ok=False)
        self.assertEqual(guard.state, "fallback")
        self.assertEqual(self.field(self.events(guard, "probes-paused")[0], "reason"), "inference-error")

    def test_probes_ignore_a_deadline_that_the_overload_tightened(self):
        guard = self.warm_guard()
        n = 48
        for _ in range(3):
            self.play(guard, n, 60, 0.02)
            n += 60
            self.drops(guard, 2)
        self.assertEqual(guard.state, "fallback", "the drops continued for three seconds")
        self.assertLess(guard.budget(DURATION), 0.12)
        # RIFE needs 0.12 s: inside the full deadline, outside the tightened one.
        started = self.clock.now
        n = self.recover(guard, n, 0.12)
        self.assertLess(self.clock.now - started, 5.5, "a tightened deadline must not delay recovery")
        self.assertEqual(guard.budget_scale, 1.0)
        self.assertTrue(all(self.play(guard, n, 48, 0.12)))

    def test_probes_wait_for_abandoned_inference_to_drain(self):
        guard = self.warm_guard()
        for n in (48, 49):
            self.assertEqual(guard.issue(n, DURATION), "race")
        guard.observe(0, avsync=0.5)
        self.clock.now += 1.1
        guard.observe(0, avsync=0.5)
        self.assertEqual(guard.state, "fallback")
        self.clock.now = guard.retry_at + 0.01
        self.assertIsNone(guard.issue(50, DURATION), "old inference must drain before the probes start")
        guard.completed(48)
        guard.completed(49)
        self.assertEqual(guard.issue(51, DURATION), "shadow")

    def test_a_pause_during_the_probes_restarts_the_measurement(self):
        guard = self.warm_guard()
        n = self.overload(guard)
        self.clock.now = guard.retry_at + 0.01
        self.play(guard, n, 100, 0.02)
        self.clock.now += 30.0
        self.play(guard, n + 100, 150, 0.02)
        self.assertEqual(guard.state, "trial", "the measurement starts again after the pause")
        self.play(guard, n + 250, 60, 0.02)
        self.assertEqual(guard.state, "interpolating")
        self.assertFalse(self.events(guard, "probes-paused"))

    def test_speed_changes_retest_a_bypassed_pipeline(self):
        guard = self.warm_guard()
        n = self.overload(guard)
        guard.set_speed(0.5)
        self.assertEqual(guard.issue(n, DURATION), "shadow")

    def test_drops_reported_just_after_recovery_are_not_blamed_on_rife(self):
        guard = self.warm_guard()
        n = self.overload(guard)
        self.recover(guard, n)
        self.drops(guard, 1)  # MPV dropped this while source frames were shown.
        self.assertEqual(guard.state, "interpolating")
        self.assertEqual(guard.budget_scale, 1.0)

    def test_repeated_flaps_need_a_longer_clean_time(self):
        guard = self.warm_guard()
        n = 48
        needs = []
        waits = []
        for _ in range(4):
            n = self.overload(guard, n)
            needs.append(self.field(self.events(guard, "bypass")[-1], "need"))
            probes_started = guard.retry_at
            n = self.recover(guard, n)
            waits.append(round(self.clock.now - probes_started))
        self.assertEqual(needs, ["3.000", "6.000", "12.000", "12.000"])
        self.assertEqual(waits, [4, 7, 13, 13], "the warm-up and the clean time")
        # A minute of clean playback forgets the flaps.
        self.play(guard, n, 48 * 65, 0.02)
        self.overload(guard, n + 48 * 65)
        self.assertEqual(self.field(self.events(guard, "bypass")[-1], "need"), "3.000")


class ColorPropertiesTests(unittest.TestCase):
    def setUp(self):
        tree = ast.parse(SCRIPT.read_text(encoding="utf-8"))
        definition = next(node for node in tree.body if isinstance(node, ast.FunctionDef)
                          and node.name == "frame_color_properties")
        namespace = {"vs": SimpleNamespace(MATRIX_BT709=1, RANGE_FULL=0, RANGE_LIMITED=1),
                     "matrix_names": {1: "709", 6: "170m", 9: "2020ncl"}}
        exec(compile(ast.Module(body=[definition], type_ignores=[]), str(SCRIPT), "exec"), namespace)
        self.color = namespace["frame_color_properties"]

    def test_mpv_legacy_matrix_and_native_matrix_are_respected(self):
        self.assertEqual(self.color({"_ColorSpace": 9, "_ColorRange": 1}), (9, 1))
        self.assertEqual(self.color({"_ColorSpace": 6, "_ColorRange": 0}), (6, 0))
        self.assertEqual(self.color({"_Matrix": 6, "_ColorSpace": 9}), (6, 1))
        self.assertEqual(self.color({"_Matrix": 2, "_ColorSpace": 9}), (9, 1))

    def test_modern_range_and_unknown_metadata_have_safe_defaults(self):
        self.assertEqual(self.color({"_Range": 1, "_ColorRange": 1}), (1, 0))
        self.assertEqual(self.color({"_Range": 0}), (1, 1))
        self.assertEqual(self.color({"_ColorSpace": 999, "_ColorRange": 99}), (1, 1))
        self.assertEqual(self.color({}), (1, 1))

    def test_advanced_matrices_require_enough_metadata_to_convert_safely(self):
        fake_vs = SimpleNamespace(MATRIX_BT709=1, RANGE_FULL=0, RANGE_LIMITED=1)
        supported = load_guard(Clock(), vs=fake_vs)["color_conversion_supported"]
        for matrix in (10, 12, 13, 14):
            self.assertFalse(supported({"_ColorSpace": matrix}))
        self.assertTrue(supported({"_ColorSpace": 9}))
        self.assertTrue(supported({"_Matrix": 10, "_Transfer": 14}))
        self.assertTrue(supported({"_Matrix": 14, "_Transfer": 16, "_Primaries": 9}))


class PlaybackBridgeTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.clock = Clock()
        tree = ast.parse(SCRIPT.read_text(encoding="utf-8"))
        definition = next(node for node in tree.body if isinstance(node, ast.ClassDef)
                          and node.name == "RifePlaybackBridge")
        self.namespace = namespace = {
            "os": os, "json": json, "tempfile": tempfile, "Lock": Lock, "Thread": threading.Thread,
            "weakref": weakref, "sleep": time.sleep, "localtime": time.localtime, "strftime": time.strftime,
            "perf_counter": self.clock, "wall_time": lambda: 1000 + self.clock.now}
        exec(compile(ast.Module(body=[definition], type_ignores=[]), str(SCRIPT), "exec"), namespace)
        self.bridge = namespace["RifePlaybackBridge"](directory=self.directory.name, pid=123, start=False)
        self.guard = load_guard(self.clock)["RifePlaybackGuard"](2, 1)

    def control(self, **changes):
        value = {"pid": 123, "speed": 0.5, "updatedAt": 1000 + self.clock.now, **changes}
        Path(self.bridge.control_path).write_text(json.dumps(value), encoding="utf-8")

    def feedback(self, **changes):
        value = {"pid": 123, "sequence": 1, "drops": 4, "avsync": 0.01, "paused": False,
                 "updatedAt": int(1000 + self.clock.now), **changes}
        Path(self.bridge.feedback_path).write_text(json.dumps(value), encoding="utf-8")

    def test_presentation_feedback_is_validated(self):
        self.bridge.poll()
        self.assertIsNone(self.bridge.feedback(), "no feedback before MPV reports")
        self.feedback()
        self.bridge.poll()
        self.assertEqual(self.bridge.feedback(), (4, 0.01))
        for changes in ({"pid": 456, "drops": 50}, {"updatedAt": 0, "drops": 50}, {"drops": -1}):
            self.clock.now += 0.2
            self.feedback(**changes)
            self.bridge.poll()
            self.assertEqual(self.bridge.feedback(), (4, 0.01))
        Path(self.bridge.feedback_path).write_text("{", encoding="utf-8")
        self.bridge.poll()
        self.assertEqual(self.bridge.feedback(), (4, 0.01))
        self.feedback(drops=7, paused=True, avsync=3.0)
        self.bridge.poll()
        self.assertEqual(self.bridge.feedback(), (7, None), "a paused offset is not playback lag")

    def test_an_offset_without_fresh_reports_expires(self):
        self.feedback(avsync=0.4)
        self.bridge.poll()
        self.assertEqual(self.bridge.feedback(), (4, 0.4))
        self.clock.now += 1.0
        self.bridge.poll()
        self.assertEqual(self.bridge.feedback(), (4, 0.4), "a report stays valid for a few seconds")
        self.clock.now += 8.0  # MPV stopped reporting; the file is now stale.
        self.bridge.poll()
        self.assertEqual(self.bridge.feedback(), (4, None), "a stale offset must not hold a bypass")

    def test_decisions_and_periodic_statistics_reach_the_trace_file(self):
        self.bridge.attach(self.guard)
        self.feedback(drops=4)
        self.bridge.poll()
        self.assertFalse(Path(self.bridge.trace_path).exists(), "nothing happened yet")
        for n in (0, 1):
            self.assertEqual(self.guard.issue(n, 1 / 48), "race")
            self.guard.completed(n)
            self.guard.delivered(n, True)
        with self.guard.lock:
            self.guard._bypass(self.clock.now, "test", late=7)
        self.clock.now += 6.0
        self.feedback(drops=9)
        self.bridge.poll()
        lines = Path(self.bridge.trace_path).read_text(encoding="utf-8").splitlines()
        self.assertEqual(len(lines), 2)
        self.assertRegex(lines[0], r"^\d\d:\d\d:\d\d bypass reason=test need=3\.000 late=7 deadline=1\.00$")
        self.assertRegex(lines[1], r"stats mode=fallback seconds=6\.0 source=1 generated=1 source_instead=0 "
                                   r"mpv_drops=5 avsync=0\.010 deadline=1\.00$")
        self.clock.now += 6.0
        self.bridge.poll()
        self.assertEqual(len(Path(self.bridge.trace_path).read_text(encoding="utf-8").splitlines()), 2,
                         "a paused player writes no statistics")

    def test_old_trace_files_are_removed_and_other_files_stay(self):
        self.bridge.wall_clock = time.time
        directory = Path(self.directory.name)
        old = directory / "streamee-rife-111-trace.log"
        recent = directory / "streamee-rife-222-trace.log"
        own = Path(self.bridge.trace_path)
        other = directory / "streamee-rife-111-status.json"
        for path in (old, recent, own, other):
            path.write_text("x", encoding="utf-8")
        long_ago = time.time() - 8 * 24 * 3600
        for path in (old, own, other):
            os.utime(path, (long_ago, long_ago))
        self.bridge.prune_traces()
        self.assertFalse(old.exists(), "a trace older than a week is removed")
        self.assertTrue(recent.exists())
        self.assertTrue(own.exists(), "the trace of this player stays")
        self.assertTrue(other.exists(), "only trace files are removed")

    def test_statistics_include_the_timing_of_generated_frames(self):
        self.bridge.attach(self.guard)
        self.feedback()
        self.bridge.poll()
        for n in (0, 1, 2, 3):
            self.assertEqual(self.guard.issue(n, 1 / 48), "race")
            if n == 3:
                self.clock.now += 0.03
            self.guard.completed(n)
            self.guard.delivered(n, True, 0.03 if n == 3 else 0.0)
        self.clock.now += 6.0
        self.feedback()
        self.bridge.poll()
        line = Path(self.bridge.trace_path).read_text(encoding="utf-8").splitlines()[-1]
        self.assertRegex(line, r" deadline=1\.00 rife_ms=30/30/30 shown_ms=30/30/30 wait_ms=30 gap_ms=30$")

    def test_speed_updates_reject_stale_malformed_and_wrong_player_controls(self):
        self.control()
        self.bridge.poll()
        self.assertEqual(self.bridge.speed(), 0.5)
        for changes in ({"pid": 456}, {"updatedAt": 0}, {"speed": float("nan")}):
            self.clock.now += 0.3
            self.control(**changes)
            self.bridge.poll()
            self.assertEqual(self.bridge.speed(), 0.5)
        Path(self.bridge.control_path).write_text("{", encoding="utf-8")
        self.bridge.poll()
        self.assertEqual(self.bridge.speed(), 0.5)
        self.control(speed=2)
        self.bridge.poll()
        self.assertEqual(self.bridge.speed(), 2)

    def test_frame_callbacks_never_touch_files(self):
        self.control()
        self.feedback()
        self.bridge.poll()
        def forbidden(*args, **kwargs):
            raise AssertionError("file I/O on the frame path stalls every queued frame")
        self.namespace["open"] = forbidden
        self.assertEqual((self.bridge.speed(), self.bridge.feedback()), (0.5, (4, 0.01)))

    def test_background_polling_publishes_and_retires_on_reload(self):
        self.namespace["perf_counter"] = time.perf_counter
        self.namespace["wall_time"] = time.time
        self.clock.now = time.time() - 1000
        self.control()
        bridge_type = self.namespace["RifePlaybackBridge"]
        bridge_type.POLL_INTERVAL = 0.01
        self.addCleanup(os.environ.pop, bridge_type.GENERATION_KEY, None)
        first = bridge_type(directory=self.directory.name, pid=123)
        first.attach(self.guard)
        deadline = time.time() + 2
        while (first.speed() != 0.5 or not Path(first.status_path).exists()) and time.time() < deadline:
            time.sleep(0.01)
        self.assertEqual(first.speed(), 0.5)
        self.assertTrue(Path(first.status_path).exists())
        second = bridge_type(directory=self.directory.name, pid=123)
        self.control(speed=2)
        deadline = time.time() + 2
        while second.speed() != 2 and time.time() < deadline:
            time.sleep(0.01)
        time.sleep(0.05)
        self.assertEqual(second.speed(), 2)
        self.assertEqual(first.speed(), 0.5, "a reloaded script's bridge stops polling")

    def test_published_rates_and_fallback_counters_exclude_repeated_frames(self):
        self.guard.observe(0)
        self.bridge.publish(self.guard)
        for n in (0, 1):
            self.assertEqual(self.guard.issue(n, 1 / 48), "race")
            self.guard.completed(n)
            self.guard.delivered(n, True)
        for n in (3, 5):
            self.assertEqual(self.guard.issue(n, 1 / 48), "race")
            self.clock.now += 0.4
            self.guard.delivered(n, False)
        with self.guard.lock:
            self.guard._bypass(self.clock.now, "test")
        self.assertEqual(self.guard.state, "fallback")
        self.assertIsNone(self.guard.issue(7, 1 / 48))
        self.guard.delivered(7, False)
        self.bridge.publish(self.guard)
        status = json.loads(Path(self.bridge.status_path).read_text(encoding="utf-8"))
        self.assertEqual(status["mode"], "fallback")
        self.assertEqual(status["originalFrames"], 1)
        self.assertEqual(status["generatedFrames"], 1)
        self.assertEqual(status["fallbackFrames"], 3)
        self.assertAlmostEqual(status["generatedFps"], 1 / 0.8)
        self.assertAlmostEqual(status["sourceFps"], 1 / 0.8)
        self.assertFalse(Path(self.bridge.status_path + ".tmp").exists())


try:
    import vapoursynth as vs
except ImportError:
    vs = None


@unittest.skipIf(vs is None, "VapourSynth is optional on non-Windows test hosts")
class VapourSynthGuardTests(unittest.TestCase):
    def test_unsupported_hdr_metadata_bypasses_the_conversion_branch(self):
        clock = Clock()
        core = vs.core
        functions = load_guard(clock, core, vs)
        source = core.std.BlankClip(width=16, height=16, format=vs.YUV420P10, length=10)
        source = source.std.SetFrameProps(_ColorSpace=14)
        calls = []
        def should_not_run(n, f):
            calls.append(n)
            raise AssertionError("Incomplete ICtCp metadata must not enter RIFE conversion")
        interpolated = core.std.Interleave([source] * 2)
        interpolated = core.std.ModifyFrame(interpolated, clips=interpolated, selector=should_not_run)
        output = functions["guard_playback"](source, interpolated, 2, 2)
        for n in range(8):
            self.assertEqual(bytes(output.get_frame(n)[0]), bytes(source.get_frame(n // 2)[0]))
        self.assertEqual(calls, [])

    def clips(self, multiplier, inference_delay):
        core = vs.core
        source = core.std.BlankClip(width=16, height=16, format=vs.YUV420P8, length=60)

        def source_properties(n, f):
            frame = f.copy()
            frame.props["_DurationNum"] = 1 if n % 2 == 0 else 2
            frame.props["_DurationDen"] = 24
            frame.props["_Matrix"] = 9
            frame.props["_ColorRange"] = 1
            frame.props["SourceFrame"] = n
            return frame

        source = core.std.ModifyFrame(source, clips=source, selector=source_properties)
        generated = source.std.BlankClip(color=[235, 128, 128], keep=True)
        generated = core.std.CopyFrameProps(generated, source)
        calls = []

        def inference(n, f):
            calls.append(n)
            time.sleep(inference_delay)
            return f

        generated = core.std.ModifyFrame(generated, clips=generated, selector=inference)
        return source, core.std.Interleave([source] + [generated] * (multiplier - 1)), calls

    def check_frame(self, frame, source, n, multiplier):
        expected = source.get_frame(n // multiplier)
        duration = frame.props["_DurationNum"] / frame.props["_DurationDen"]
        self.assertAlmostEqual(duration, expected.props["_DurationNum"] / 24 / multiplier)
        self.assertEqual(frame.props["SourceFrame"], n // multiplier)
        self.assertEqual(frame.props["_Matrix"], 9)
        self.assertEqual(frame.props["_ColorRange"], 1)
        if frame[0][0, 0] == 235:
            return True
        self.assertEqual(bytes(frame[0]), bytes(expected[0]), "fallback must use source pixels")
        return False

    def test_fast_inference_is_shown(self):
        for multiplier in (2, 3):
            source, interpolated, _ = self.clips(multiplier, 0.0)
            output = load_guard(time.perf_counter, vs.core, vs)["guard_playback"](source, interpolated, multiplier, 2)
            shown = [self.check_frame(output.get_frame(n), source, n, multiplier) for n in range(36)]
            warm = 2 * multiplier  # Frames issued before the first inference completes show the source.
            self.assertEqual(shown[warm:], [n % multiplier != 0 for n in range(warm, 36)])

    def test_late_inference_is_replaced_by_source_frames_without_stalling(self):
        for multiplier in (2, 3):
            source, interpolated, calls = self.clips(multiplier, 0.3)
            output = load_guard(time.perf_counter, vs.core, vs)["guard_playback"](source, interpolated, multiplier, 2)
            started = time.perf_counter()
            shown = [self.check_frame(output.get_frame(n), source, n, multiplier) for n in range(48)]
            elapsed = time.perf_counter() - started
            self.assertFalse(any(shown), "late inference must not be shown")
            # A blocking pipeline would wait 0.3 s for every committed inference.
            self.assertLess(elapsed, 0.3)
            time.sleep(1.4)
            # Work queued while TensorRT initializes is bounded by the queue
            # depth (four by default) instead of growing with every frame.
            self.assertEqual(calls, list(range(len(calls))))
            self.assertLessEqual(len(calls), 4, "slow inference must not accumulate a backlog")

    def test_original_frames_come_from_the_source_without_the_rife_branch(self):
        core = vs.core
        source, interpolated, _ = self.clips(2, 0.0)
        pulled = []

        def record(n, f):
            pulled.append(n)
            return f

        interpolated = core.std.ModifyFrame(interpolated, clips=interpolated, selector=record)
        guard_playback = load_guard(time.perf_counter, core, vs)["guard_playback"]
        output = guard_playback(source, interpolated, 2, 2)
        shown = [self.check_frame(output.get_frame(n), source, n, 2) for n in range(24)]
        time.sleep(0.2)
        self.assertTrue(any(shown), "generated frames still come from RIFE")
        self.assertFalse(any(shown[::2]))
        self.assertTrue(pulled)
        self.assertEqual([n for n in pulled if n % 2 == 0], [], "an original frame needs no conversion")
        # With a reduced processing size the originals stay in the RIFE branch.
        pulled.clear()
        output = guard_playback(source, interpolated, 2, 2, source_originals=False)
        for n in range(24):
            output.get_frame(n)
        time.sleep(0.2)
        self.assertTrue([n for n in pulled if n % 2 == 0])

    def test_engine_preparation_waits_for_inference(self):
        source, interpolated, _ = self.clips(2, 0.05)
        output = load_guard(time.perf_counter, vs.core, vs)["guard_playback"](
            source, interpolated, 2, 2, queue_frames=4, realtime=False)
        shown = [self.check_frame(output.get_frame(n), source, n, 2) for n in range(6)]
        self.assertEqual(shown, [False, True] * 3)


class StartupFailureReportTests(unittest.TestCase):
    """A model that fails to start leaves a report so Streamee can load it again."""

    def setUp(self):
        tree = ast.parse(SCRIPT.read_text(encoding="utf-8"))
        names = {"report_startup_failure", "clear_startup_failure"}
        definitions = [node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name in names]
        self.assertEqual(len(definitions), 2)
        self.namespace = {"os": os, "json": json, "tempfile": tempfile, "wall_time": lambda: 1000.5}
        exec(compile(ast.Module(body=definitions, type_ignores=[]), str(SCRIPT), "exec"), self.namespace)
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)

    def test_failure_is_reported_and_cleared_for_the_player_process(self):
        path = self.namespace["report_startup_failure"](
            RuntimeError("operator (): enqueue error"), directory=self.directory.name, pid=4321)
        self.assertEqual(Path(path).name, "streamee-rife-4321-failed.json")
        report = json.loads(Path(path).read_text(encoding="utf-8"))
        self.assertEqual(report, {"pid": 4321, "failedAt": 1000.5, "error": "operator (): enqueue error"})
        self.assertFalse(Path(path + ".tmp").exists())
        self.namespace["clear_startup_failure"](directory=self.directory.name, pid=4321)
        self.assertFalse(Path(path).exists())
        # Nothing to clear is not an error.
        self.namespace["clear_startup_failure"](directory=self.directory.name, pid=4321)

    def test_build_failure_writes_the_report_before_mpv_disables_the_filter(self):
        source = SCRIPT.read_text(encoding="utf-8")
        build = source[source.index("try:\n    smooth = RIFE("):source.index("if stage_clock:\n    smooth = stage_clock.stamp(smooth, \"rife\")")]
        self.assertIn("report_startup_failure(error)", build)
        self.assertIn("raise\n", build)
        self.assertIn("clear_startup_failure()", build)


if __name__ == "__main__":
    unittest.main(verbosity=2)
