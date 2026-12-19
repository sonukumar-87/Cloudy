"""One-shot Act pace through the real menu, Tk queue and worker, with no desktop."""

from contextlib import contextmanager, ExitStack
from pathlib import Path
import queue
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, Mock, patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
    import test_engine
    import test_gui
    import test_tray
    from cloudy_portable import gui, tray


CHAIN = "reload then new tab"
SYSTEMS = ("win32", "linux")


@contextmanager
def preview(platform, *, launch_only=False):
    backend = SimpleNamespace(Icon=test_tray.Icon, Menu=test_tray.Menu, MenuItem=test_tray.Item)
    pillow = SimpleNamespace(Image=Mock(), ImageDraw=Mock())
    with (patch.object(sys, "platform", platform),
          patch.dict(sys.modules, {"pystray": backend, "PIL": pillow}), ExitStack() as cleanup):
        case = test_gui.Preview()
        cleanup.callback(case.doCleanups)
        case.setUp()
        # Give the image and pace checkboxes different identities.
        case.tk.Checkbutton.reset_mock()
        case.tk.Checkbutton.side_effect = lambda *args, **kwargs: MagicMock()
        desktop = Mock(spec_set=["launch_only", "active", "identity", "shortcut"])
        desktop.launch_only.return_value = launch_only
        desktop.active.return_value = "chrome"
        desktop.identity.return_value = (31, 42, 56) if platform == "win32" else ("chrome", 26, 27)
        ui = case.ui = case.preview(desktop)
        ui._message = Mock()
        args, kwargs = case.tray_factory.call_args
        quick = ui.tray = tray.QuickTray(*args, **kwargs)
        cleanup.callback(quick.stop)
        session = quick._session = tray._Session(args[0], quick._state, quick._foreground,
                                                 allow_background=quick._allow_background)
        session.ready.set()
        icon = tray._make_icon(session)
        ui._update_tray()

        def item(label="Slow next task"):
            return next((entry for entry in icon.menu if entry.value("text") == label), None)

        def click(entry):
            entry.action(icon, entry)

        yield case, item, click
        case.mic.assert_not_called()
        case.thread.assert_not_called()


def execute(ui, stop, planner=None):
    """Run the accepted job synchronously and replace real waits with virtual time."""
    job = ui.current
    job.dispatched = True
    job.cancel = stop
    events = queue.SimpleQueue()
    clock = SimpleNamespace(monotonic=lambda: stop.now)
    with (patch.object(gui.engine, "time", clock),
          patch.object(gui, "planner_for", return_value=planner) as factory,
          patch.object(gui, "_capture", side_effect=AssertionError("Unexpected capture"))):
        gui._execute(ui.desktop, job, events)
        if planner is None:
            factory.assert_not_called()
    while not events.empty():
        event = events.get_nowait()
        ui._event(*event)
        if event[0] == "done":
            return event[2]
    raise AssertionError("Missing job completion")


class ActionPaceTests(unittest.TestCase):
    def test_window_and_tray_share_one_choice_and_default_to_normal(self):
        for platform in SYSTEMS:
            with self.subTest(platform=platform), preview(platform) as (case, item, click):
                ui = case.ui
                box = next(c for c in case.tk.Checkbutton.call_args_list
                           if c.kwargs.get("text") == "Slow next task")
                self.assertIs(box.args[0], ui.examples)
                self.assertTrue(box.kwargs["takefocus"])
                self.assertTrue(item().value("enabled"))
                self.assertFalse(item().value("checked"))
                choice = box.kwargs["variable"]
                original = item()
                click(original)
                self.assertFalse(choice.get())  # No Tk changes on the tray thread.
                ui._poll()
                self.assertTrue(choice.get())
                self.assertTrue(item().value("checked"))
                click(item())
                choice.set(False)  # Tk updates the variable before invoking its command.
                box.kwargs["command"]()
                click(original)
                ui._poll()
                self.assertFalse(choice.get())
                self.assertFalse(item().value("checked"))
                self.assertIsNone(ui.current)
                ui._stop_tray()
                choice.set(True)
                box.kwargs["command"]()
                self.assertTrue(ui._submit(CHAIN, False))
                self.assertTrue(ui.current.slow)
                self.assertFalse(choice.get())

    def test_skips_rejections_single_actions_guide_and_background(self):
        for platform in SYSTEMS:
            with self.subTest(platform=platform), preview(platform) as (case, item, click):
                ui = case.ui
                click(item())
                ui._poll()
                self.assertFalse(ui._submit("Unmatched request", False))
                for text in ("reload", "Open calculator", "Open example.org", "Type sample"):
                    self.assertTrue(ui._submit(text, False))
                    self.assertFalse(ui.current.slow)
                    case.finish(ui.current)
                self.assertTrue(ui._submit(CHAIN, True, guide_only=True))
                self.assertFalse(ui.current.slow)
                case.finish(ui.current)
                ui._select_mode(True)
                self.assertFalse(item().value("enabled"))
                self.assertTrue(ui._submit(CHAIN, False))
                self.assertFalse(ui.current.slow)
                case.finish(ui.current)
                ui._select_mode(False, True)
                self.assertFalse(item().value("enabled"))
                ui._event("editors", ui.target_scan, [(object(), "Practice")])
                ui.editor_box.current.return_value = 0
                self.assertTrue(ui._submit("Type sample", False))
                self.assertFalse(ui.current.slow)
                case.finish(ui.current)
                ui._select_mode(False)
                self.assertTrue(item().value("checked"))
                self.assertTrue(ui._submit(CHAIN, True))
                self.assertTrue(ui.current.slow)
                self.assertFalse(item().value("checked"))

    def test_rapid_mode_changes_reselect_stop_and_quit_retire_callbacks(self):
        for platform in SYSTEMS:
            with self.subTest(platform=platform), preview(platform) as (case, item, click):
                ui = case.ui
                for modes in (("act",), ("guide", "background", "act"), ("background", "act")):
                    retained = item()
                    click(retained)
                    for mode in modes:
                        ui._select_mode(mode == "guide", mode == "background")
                    click(retained)
                    ui._poll()
                    self.assertFalse(item().value("checked"))
                # All three clicks can arrive before Tk processes the first.
                click(item("Guide only"))
                click(item("Act (foreground)"))
                click(item())
                ui._poll()
                self.assertEqual(ui.selected_mode.get(), "act")
                self.assertFalse(item().value("checked"))
                fresh = item()
                click(fresh)
                click(fresh)
                ui._poll()
                self.assertTrue(ui.slow_next)
                retained = item()
                click(item("Stop"))
                click(retained)
                ui._poll()
                click(retained)
                ui._poll()
                self.assertFalse(ui.slow_next)
                click(item())
                ui._poll()
                self.assertTrue(ui.slow_next)
                ui._close()
                click(fresh)
                self.assertFalse(ui.slow_next)

    def test_acceptance_freezes_pace_and_rejects_clicks_across_queue(self):
        for platform in SYSTEMS:
            with self.subTest(platform=platform), preview(platform) as (case, item, click):
                ui = case.ui
                ui._toggle_pace()
                retained = item()
                click(retained)
                self.assertTrue(ui._submit("reload", True))
                self.assertFalse(ui.current.slow)
                ui._poll()
                self.assertTrue(ui.slow_next)
                self.assertTrue(ui._submit(CHAIN, True))
                self.assertTrue(ui._submit(CHAIN, False))
                first, second = ui.pending
                busy = item()
                self.assertFalse(busy.value("enabled"))
                ui.pace_button.configure.assert_called_with(state="disabled")
                click(busy)
                ui._toggle_pace()
                ui._select_mode(True)
                ui._select_mode(False)
                ui._poll()
                case.finish(ui.current)
                self.assertIs(ui.current, first)
                self.assertTrue(first.slow)
                self.assertFalse(second.slow)
                self.assertIn("Slower steps", ui._message.call_args.args[0])
                case.finish(first)
                self.assertIs(ui.current, second)
                self.assertFalse(second.slow)
                case.finish(second)
                click(retained)
                click(busy)
                ui._poll()
                self.assertFalse(item().value("checked"))
                self.assertTrue(item().value("enabled"))
                ui.pace_button.configure.assert_called_with(state="normal")

    def test_wayland_has_no_pace_control(self):
        with preview("linux", launch_only=True) as (case, item, click):
            ui = case.ui
            self.assertIsNone(item())
            self.assertFalse(hasattr(ui, "pace_button"))
            ui._tray_action("pace")
            self.assertFalse(ui.slow_next)
            self.assertFalse(ui._submit(CHAIN, False))
            self.assertTrue(ui._submit("draw a star then draw a circle", False))
            self.assertFalse(ui.current.slow)

    def test_engine_settles_once_between_steps_and_returns_to_default(self):
        for platform in SYSTEMS:
            with self.subTest(platform=platform), preview(platform) as (case, item, click):
                ui = case.ui
                for slow, expected in ((False, 0.16), (True, 0.46), (False, 0.16)):
                    if slow:
                        click(item())
                        ui._poll()
                    self.assertTrue(ui._submit(CHAIN, True))
                    stop = test_engine.VirtualStop()
                    result = execute(ui, stop)
                    self.assertEqual((result.outcome, result.actions), ("sent", 2))
                    self.assertAlmostEqual(stop.now, expected)

    def test_answer_without_action_keeps_choice_for_new_submissions_only(self):
        with preview("win32") as (case, item, click):
            ui = case.ui
            ui.provider_name.set("Ollama")
            ui._provider()
            ui.model.set("fixture")
            ui._toggle_pace()
            self.assertTrue(ui._submit(test_engine.GOAL, True))
            self.assertTrue(ui._submit(CHAIN, True))
            planner = Mock(spec_set=["next", "close"])
            planner.next.return_value = test_engine.DONE
            stop = test_engine.VirtualStop()
            result = execute(ui, stop, planner)
            self.assertEqual((result.outcome, result.actions, stop.now), ("answer", 0, 0))
            self.assertFalse(ui.current.slow)
            case.finish(ui.current)
            self.assertTrue(item().value("checked"))
            self.assertTrue(ui._submit(test_engine.GOAL, True))
            stopped = ui.current
            self.assertTrue(stopped.slow)
            ui._stop()
            ui._event("done", stopped, result)
            self.assertFalse(item().value("checked"))

    def test_planner_uses_same_pace_to_observe_after_actions(self):
        with preview("linux") as (case, item, click):
            ui = case.ui
            ui.provider_name.set("Ollama")
            ui._provider()
            ui.model.set("fixture")
            ui._toggle_pace()
            self.assertTrue(ui._submit(test_engine.GOAL, False))
            planner = Mock(spec_set=["next", "close"])
            planner.next.side_effect = [test_engine.reply("key", "zoom_in"),
                                        test_engine.reply("key", "zoom_out"), test_engine.DONE]
            stop = test_engine.VirtualStop()
            result = execute(ui, stop, planner)
            self.assertEqual((result.outcome, result.actions, result.calls), ("answer", 2, 3))
            self.assertAlmostEqual(stop.now, 0.92)
            self.assertFalse(ui.slow_next)
            planner.close.assert_called_once()

    def test_slow_wait_obeys_stop_deadline_and_window_identity(self):
        for platform in SYSTEMS:
            for outcome in ("stopped", "timeout", "changed"):
                with self.subTest(platform=platform, outcome=outcome), preview(platform) as (case, item, click):
                    ui = case.ui
                    ui._toggle_pace()
                    self.assertTrue(ui._submit(CHAIN, True))
                    stop = test_engine.VirtualStop()
                    if outcome == "timeout":
                        # The first shortcut uses all but 100 ms of the original budget.
                        ui.desktop.shortcut.side_effect = lambda *a, **k: setattr(stop, "now", 179.9)
                    elif outcome == "stopped":
                        self.assertTrue(ui._submit(CHAIN, True))
                        stop.on_wait = ui._stop
                    else:
                        stop.on_wait = lambda: setattr(ui.desktop.identity, "return_value", (99, 98, 97))
                    result = execute(ui, stop)
                    self.assertEqual((result.outcome, result.actions), (outcome, 1))
                    self.assertAlmostEqual(stop.now, 180.0 if outcome == "timeout" else 0.46)
                    ui.desktop.shortcut.assert_called_once()
                    self.assertFalse(ui.pending)
                    self.assertIsNone(ui.current)
                    self.assertFalse(item().value("checked"))
                    self.assertTrue(item().value("enabled"))
