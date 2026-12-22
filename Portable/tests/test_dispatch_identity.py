"""Engine-to-adapter regressions. All display, keyboard and window I/O is simulated."""

from contextlib import contextmanager, nullcontext
import json
from pathlib import Path
import sys
from threading import Event
import unittest
from unittest.mock import Mock, patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from cloudy_portable import engine, linux, windows


PLANS = {
    "shortcut": {"action": "key", "value": "left"},
    "arrange": {"action": "window", "value": "left"},
    "scroll": {"action": "scroll", "value": "-1"},
    "click": {"action": "click", "x": 250, "y": 750},
    "type_text": {"action": "type", "value": "x"},
}


@contextmanager
def windows_desktop():
    desktop = windows.Desktop()
    api = desktop._api = Mock()
    api.operation.side_effect = lambda: nullcontext(api)
    api.pixels.side_effect = nullcontext
    api.target.return_value = windows._Target(11, 7, 13, 7, 111, "editor", 200, 200)
    api.bounds.return_value = (0, 0, 201, 101)
    api.pointer.return_value = (50, 75)
    yield desktop, api.target, api.send, api.arrange, api.move


@contextmanager
def x11_desktop():
    desktop = linux.Desktop()
    x = Mock()
    x.target.return_value = linux._Target("editor", 11, 111)
    x.bounds.return_value = (0, 0, 201, 101)
    x.pointer.return_value = (50, 75)
    # One client directly under the root. Hit testing follows the live target.
    x.root, x.size, x.id_mask = 1, (800, 600), 255
    x.monitors.return_value = [((0, 0, 800, 600), True)]
    x._translate.side_effect = lambda root, node, a, b: (x.target().window if node == root else 0, a, b)
    x.hit.side_effect = lambda *args: linux._X11.hit(x, *args)
    x._client_app.return_value = "editor"
    x._foreground.side_effect = lambda: x.target().window
    x._id.side_effect = lambda key: x.target().focus
    keys = {"Left": (113, 0), "x": (53, 0)}
    with patch.object(desktop, "launch_only", return_value=False), \
            patch.object(linux, "_connect", side_effect=lambda: nullcontext(x)), \
            patch.object(linux, "_keyboard", side_effect=lambda conn: nullcontext((keys, Mock()))), \
            patch.object(linux, "_WindowManager") as manager:
        yield desktop, x.target, x.pair, manager.return_value.arrange, None


class DispatchIdentityTests(unittest.TestCase):
    def test_stop_during_last_key_pair_preserves_the_sent_action_count(self):
        # Like the live Tk check, the first key reaches the editor *before*
        # Stop. Count that input without ever sending the following key.
        for fixture in (windows_desktop, x11_desktop):
            with self.subTest(platform=fixture.__name__), fixture() as devices:
                desktop, _, send, _, _ = devices
                stop = Event()
                send.side_effect = lambda *args, **kwargs: stop.set()
                runner = engine.Engine(desktop, settle=0)
                result = runner.run("Press left then press backspace", stop=stop)
                send.assert_called_once()
                self.assertEqual((result.outcome, result.actions, result.calls, result.captures),
                                 ("stopped", 1, 0, 0))

    def test_stop_counts_only_fully_sent_edits_and_always_warns_on_typing(self):
        for fixture in (windows_desktop, x11_desktop):
            for literal, count in (("x", 1), ("xx", 0)):
                with self.subTest(platform=fixture.__name__, text=literal), fixture() as devices:
                    desktop, _, send, _, _ = devices
                    stop = Event()
                    send.side_effect = lambda *args, **kwargs: stop.set()
                    result = engine.Engine(desktop, settle=0).run("Type " + literal, stop=stop)
                    send.assert_called_once()
                    self.assertEqual((result.outcome, result.actions, result.text),
                                     ("stopped", count, engine.EDIT_WARNING))

    def exercise(self, scenario):
        for fixture in (windows_desktop, x11_desktop):
            for method, plan in PLANS.items():
                # Visual and text-only plans get their identities from different reads.
                for visual in ((True,) if method == "click" else (True, False)):
                    with self.subTest(platform=fixture.__name__, method=method, visual=visual), fixture() as devices:
                        self.check_dispatch(devices, method, plan, scenario, visual)

    def check_dispatch(self, devices, method, plan, scenario, visual):
        desktop, target, send, arrange, move = devices
        original = target.return_value
        stop = Event()
        planner = Mock(spec_set=["next"])
        planner.next.return_value = json.dumps(plan)
        dispatch = getattr(desktop, method)

        def at_entry(*args, **kwargs):
            # All engine checks have passed. Change only what the real
            # adapter sees when it acquires its input lock or X connection.
            if scenario == "window":
                target.return_value = original._replace(window=22, focus=122)
            elif scenario == "child":
                target.return_value = original._replace(focus=112)
            elif scenario == "stop":
                stop.set()
            return dispatch(*args, **kwargs)

        # End after one step so a later observation cannot mask misdelivery.
        runner = engine.Engine(desktop, planner=planner, visual=visual,
                               grab=lambda surface: b"fixture", max_steps=1, settle=0)
        with patch.object(desktop, method, side_effect=at_entry) as entry:
            result = runner.run("Help me with the current editor.", stop)

        entry.assert_called_once()
        if scenario == "stable":
            self.assertEqual(result.actions, 1)
            (arrange if method == "arrange" else send).assert_called_once()
        else:
            send.assert_not_called()
            arrange.assert_not_called()
            if move is not None:
                move.assert_not_called()
            self.assertEqual(result.actions, 0)
            if scenario == "stop":
                self.assertEqual(result.outcome, "stopped")

        budget = planner.next.call_args.args[-1]
        self.assertIsInstance(budget, engine.RequestBudget)
        self.assertIs(budget.event, stop)
        self.assertIs(entry.call_args.kwargs.get("cancel"), budget)
        self.assertEqual(entry.call_args.kwargs.get("identity"), tuple(original))

    def test_stable_target_accepts_one_action(self):
        self.exercise("stable")

    def test_same_app_window_switch_at_adapter_entry_blocks_input(self):
        self.exercise("window")

    def test_focus_switch_inside_original_window_blocks_input(self):
        self.exercise("child")

    def test_stop_at_adapter_entry_blocks_input(self):
        self.exercise("stop")
