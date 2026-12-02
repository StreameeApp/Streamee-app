"""Exercise the playback guard without loading a TensorRT model."""

import ast
import json
import os
import tempfile
import time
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
    names = {"RifePlaybackGuard", "guard_playback", "frame_color_properties", "color_conversion_supported"}
    definitions = [
        node for node in tree.body
        if (isinstance(node, (ast.ClassDef, ast.FunctionDef)) and node.name in names)
        or (isinstance(node, ast.Assign) and any(getattr(target, "id", None) == "RIFE_INPUT_WAIT" for target in node.targets))
    ]
    assert len(definitions) == 5
    namespace = {"Lock": Lock, "deque": deque, "futures_wait": futures_wait, "monotonic": clock,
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
            self.clock.now += latency
            on_time = deadline is not None and self.clock.now <= deadline
            guard.completed(n)
            if kind == "race":
                guard.delivered(n, on_time)
                shown.append(on_time)
            self.clock.now -= latency
        return shown

    def warm_guard(self, multiplier=2, queue_frames=8):
        guard = self.guard_type(multiplier, 2, queue_frames)
        shown = self.play(guard, 0, 48, 0.02)
        self.assertFalse(any(shown[:multiplier]), "frames queued behind engine initialization show source frames")
        self.assertTrue(all(shown[multiplier:]))
        self.assertEqual(guard.snapshot()["mode"], "interpolating")
        return guard

    def overload(self, guard, start=48):
        for n in (start + 1, start + 3):
            self.assertEqual(guard.issue(n, DURATION), "race")
            self.clock.now += 0.3
            guard.delivered(n, False)
        self.assertEqual(guard.state, "fallback")
        guard.completed(start + 1)
        guard.completed(start + 3)
        return start + 5

    def test_healthy_playback_shows_every_interpolated_frame(self):
        for multiplier in (2, 3):
            for queue in (4, 8):
                guard = self.guard_type(multiplier, 2, queue)
                shown = self.play(guard, 0, 300, 0.02, duration=1 / (24 * multiplier))
                self.assertTrue(all(shown[multiplier:]))
                self.assertEqual(guard.state, "interpolating")
                self.assertFalse(guard.inflight)

    def test_deadline_is_the_queue_depth_minus_one_frame(self):
        guard = self.guard_type(2, 2, 8)
        self.assertAlmostEqual(guard.budget(DURATION), 7 * DURATION)
        guard.set_speed(2.0)
        self.assertAlmostEqual(guard.budget(DURATION), 3.5 * DURATION)
        self.assertAlmostEqual(self.guard_type(2, 1, 1).budget(DURATION), 0.75 * DURATION)

    def test_cold_start_lateness_does_not_disable_interpolation(self):
        guard = self.guard_type(2, 2, 8)
        for n in range(8):
            self.assertEqual(guard.issue(n, DURATION), "race")
        self.assertEqual(guard.snapshot()["mode"], "trial")
        self.assertIsNone(guard.deadline(1), "cold inference must not delay the picture")
        self.clock.now += 0.2
        for n in range(8):
            guard.delivered(n, False)
        self.assertIsNone(guard.issue(8, DURATION), "a full cold queue must not grow")
        guard.completed(0)
        self.assertFalse(guard.warm, "original slots do not prove TensorRT is initialized")
        self.clock.now += 1.6
        for n in range(8):
            guard.completed(n)
        self.assertEqual(guard.state, "interpolating")
        self.assertTrue(all(self.play(guard, 9, 48, 0.02)))
        self.assertEqual(guard.snapshot()["mode"], "interpolating")

    def test_repeated_misses_switch_to_source_frames_without_waiting(self):
        guard = self.warm_guard()
        start = self.overload(guard)
        self.assertEqual(guard.snapshot()["fallbackReason"], "processing")
        for n in range(start, start + 60):
            self.assertIsNone(guard.issue(n, DURATION), "fallback must not queue more GPU work")
            self.assertIsNone(guard.deadline(n))
            guard.delivered(n, False)

    def test_frames_already_queued_stop_waiting_once_overloaded(self):
        guard = self.warm_guard()
        for n in range(100, 104):
            self.assertEqual(guard.issue(n, DURATION), "race")
        self.clock.now += 0.3
        guard.delivered(100, False)
        guard.delivered(101, False)
        self.assertEqual(guard.state, "fallback")
        self.assertIsNone(guard.deadline(102))

    def test_an_isolated_miss_is_tolerated(self):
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

    def test_a_full_gpu_backlog_counts_as_a_miss(self):
        guard = self.warm_guard(queue_frames=4)
        for n in range(48, 52):
            self.assertEqual(guard.issue(n, DURATION), "race")
        self.assertIsNone(guard.issue(52, DURATION))
        self.clock.now += 0.05
        self.assertIsNone(guard.issue(53, DURATION))
        self.assertEqual(guard.state, "fallback")

    def test_recovery_probes_without_showing_frames_then_resumes(self):
        messages = []
        guard = self.guard_type(3, 2, 8, report=messages.append)
        self.play(guard, 0, 48, 0.02, duration=1 / 72)
        start = self.overload(guard)
        self.clock.now = guard.retry_at + 0.01
        self.assertEqual(guard.issue(start, 1 / 72), "shadow")
        self.assertIsNone(guard.deadline(start), "a probe must never delay the picture")
        self.assertEqual(guard.snapshot()["mode"], "trial")
        guard.completed(start)
        self.play(guard, start + 1, 72, 0.03, duration=1 / 72)
        self.assertEqual(guard.state, "interpolating")
        self.assertEqual(len(messages), 2)
        self.assertTrue(all(self.play(guard, start + 80, 48, 0.03, duration=1 / 72)))

    def test_failed_probes_back_off(self):
        guard = self.warm_guard()
        n = self.overload(guard)
        for delay in (4.0, 8.0, 15.0, 15.0):
            self.clock.now = guard.retry_at + 0.01
            for _ in range(3):
                kind = guard.issue(n, DURATION)
                if kind is None:
                    break
                self.assertEqual(kind, "shadow")
                self.clock.now += 0.4
                guard.completed(n)
                n += 1
            self.assertEqual(guard.state, "fallback")
            self.assertAlmostEqual(guard.retry_at - self.clock.now, delay)

    def test_probes_wait_for_abandoned_inference_to_drain(self):
        guard = self.warm_guard()
        for n in (48, 49):
            self.assertEqual(guard.issue(n, DURATION), "race")
            self.clock.now += 0.3
            guard.delivered(n, False)
        self.assertEqual(guard.state, "fallback")
        self.clock.now = guard.retry_at + 0.01
        self.assertIsNone(guard.issue(50, DURATION), "old inference must drain before retrying")
        guard.completed(48)
        guard.completed(49)
        self.assertEqual(guard.issue(51, DURATION), "shadow")

    def test_sustained_health_resets_the_backoff(self):
        guard = self.warm_guard()
        n = self.overload(guard)
        self.clock.now = guard.retry_at + 0.01
        self.play(guard, n, 60, 0.02)
        self.assertEqual(guard.state, "interpolating")
        self.assertEqual(guard.retry_delay, 4.0)
        self.play(guard, n + 60, 400, 0.02)
        self.assertEqual(guard.retry_delay, 2.0)

    def test_late_input_does_not_count_against_inference(self):
        guard = self.warm_guard()
        self.assertEqual(guard.issue(48, DURATION), "race")
        issued = self.clock.now
        self.clock.now += 2.0  # Network buffering delays the next source frame.
        self.assertAlmostEqual(guard.deadline(48, input_ready=self.clock.now) - self.clock.now,
                               guard.budget(DURATION))
        self.assertAlmostEqual(guard.deadline(48, input_ready=issued - 1), issued + guard.budget(DURATION))

    def test_pause_does_not_look_like_overload(self):
        guard = self.warm_guard()
        n = 48
        for _ in range(30):
            self.clock.now += 30.0
            self.assertTrue(all(self.play(guard, n, 2, 0.02)))
            n += 2
        self.assertEqual(guard.state, "interpolating")

    def test_slow_playback_extends_and_fast_playback_shortens_the_deadline(self):
        guard = self.warm_guard()
        guard.set_speed(0.5)
        self.assertTrue(all(self.play(guard, 48, 120, 0.2)))
        guard.set_speed(2.0)
        self.play(guard, 200, 24, 0.2)
        self.assertEqual(guard.state, "fallback")

    def test_speed_changes_retest_a_previously_overloaded_pipeline(self):
        guard = self.warm_guard()
        start = self.overload(guard)
        guard.set_speed(0.5)
        self.assertEqual(guard.issue(start, DURATION), "shadow")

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

    def test_failed_inference_is_not_a_successful_probe(self):
        guard = self.warm_guard()
        n = self.overload(guard)
        self.clock.now = guard.retry_at + 0.01
        guard.issue(n, DURATION)
        guard.completed(n)
        guard.issue(n + 1, DURATION)
        guard.completed(n + 1, ok=False)
        self.assertEqual(guard.state, "fallback")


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
        namespace = {"os": os, "json": json, "tempfile": tempfile, "Lock": Lock,
                     "monotonic": self.clock, "wall_time": lambda: 1000 + self.clock.now}
        exec(compile(ast.Module(body=[definition], type_ignores=[]), str(SCRIPT), "exec"), namespace)
        self.bridge = namespace["RifePlaybackBridge"](directory=self.directory.name, pid=123)
        self.guard = load_guard(self.clock)["RifePlaybackGuard"](2, 1)

    def control(self, **changes):
        value = {"pid": 123, "speed": 0.5, "updatedAt": 1000 + self.clock.now, **changes}
        Path(self.bridge.control_path).write_text(json.dumps(value), encoding="utf-8")

    def test_speed_updates_reject_stale_malformed_and_wrong_player_controls(self):
        self.control()
        self.assertEqual(self.bridge.speed(), 0.5)
        for changes in ({"pid": 456}, {"updatedAt": 0}, {"speed": float("nan")}):
            self.clock.now += 0.3
            self.control(**changes)
            self.assertEqual(self.bridge.speed(), 0.5)
        self.clock.now += 0.3
        Path(self.bridge.control_path).write_text("{", encoding="utf-8")
        self.assertEqual(self.bridge.speed(), 0.5)
        self.clock.now += 0.3
        self.control(speed=2)
        self.assertEqual(self.bridge.speed(), 2)

    def test_published_rates_and_fallback_counters_exclude_repeated_frames(self):
        self.bridge.publish(self.guard)
        for n in (0, 1):
            self.assertEqual(self.guard.issue(n, 1 / 48), "race")
            self.guard.completed(n)
            self.guard.delivered(n, True)
        for n in (3, 5):
            self.assertEqual(self.guard.issue(n, 1 / 48), "race")
            self.clock.now += 0.4
            self.guard.delivered(n, False)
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
            output = load_guard(time.monotonic, vs.core, vs)["guard_playback"](source, interpolated, multiplier, 2)
            shown = [self.check_frame(output.get_frame(n), source, n, multiplier) for n in range(36)]
            warm = 2 * multiplier  # Frames issued before the first inference completes show the source.
            self.assertEqual(shown[warm:], [n % multiplier != 0 for n in range(warm, 36)])

    def test_late_inference_is_replaced_by_source_frames_without_stalling(self):
        for multiplier in (2, 3):
            source, interpolated, calls = self.clips(multiplier, 0.3)
            output = load_guard(time.monotonic, vs.core, vs)["guard_playback"](source, interpolated, multiplier, 2)
            started = time.monotonic()
            shown = [self.check_frame(output.get_frame(n), source, n, multiplier) for n in range(48)]
            elapsed = time.monotonic() - started
            self.assertFalse(any(shown), "late inference must not be shown")
            # A blocking pipeline would wait 0.3 s for every committed inference.
            self.assertLess(elapsed, 0.3)
            time.sleep(1.4)
            # Work queued while TensorRT initializes is bounded by the queue
            # depth (four by default) instead of growing with every frame.
            self.assertEqual(calls, list(range(len(calls))))
            self.assertLessEqual(len(calls), 4, "slow inference must not accumulate a backlog")

    def test_engine_preparation_waits_for_inference(self):
        source, interpolated, _ = self.clips(2, 0.05)
        output = load_guard(time.monotonic, vs.core, vs)["guard_playback"](
            source, interpolated, 2, 2, queue_frames=4, realtime=False)
        shown = [self.check_frame(output.get_frame(n), source, n, 2) for n in range(6)]
        self.assertEqual(shown, [False, True] * 3)


if __name__ == "__main__":
    unittest.main(verbosity=2)
