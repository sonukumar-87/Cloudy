"""Exercise the real tray callbacks and controller with fake widgets and devices."""

from contextlib import ExitStack, contextmanager
import os
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
    import test_gui
    import test_tray
    from cloudy_portable import gui, tray


SYSTEMS = ("win32", "x11", "wayland")
ACT, GUIDE = "Act (foreground)", "Guide only"


@contextmanager
def preview(system):
    backend = SimpleNamespace(Icon=test_tray.Icon, Menu=test_tray.Menu, MenuItem=test_tray.Item)
    pillow = SimpleNamespace(Image=Mock(), ImageDraw=Mock())
    with (patch.object(sys, "platform", "win32" if system == "win32" else "linux"),
          patch.dict(os.environ, {"DISPLAY": ":1"}, clear=True),
          patch.dict(sys.modules, {"pystray": backend, "PIL": pillow}), ExitStack() as cleanup):
        case = test_gui.Preview()
        cleanup.callback(case.doCleanups)
        case.setUp()
        case.mic.return_value.is_running = True
        case.tk.Radiobutton.reset_mock()
        desktop = Mock(spec=("launch_only", "launch", "active", "type_text"))
        desktop.launch_only.return_value = system == "wayland"
        desktop.active.return_value = "editor"
        ui = case.ui = case.preview(desktop)
        ui.device.current.return_value = 0
        case.keys = dict(call.args for call in case.root.bind.call_args_list)
        args, kwargs = case.tray_factory.call_args
        quick = ui.tray = tray.QuickTray(*args, **kwargs)
        cleanup.callback(quick.stop)
        # Exercise QuickTray.start's actual capability handoff without a native thread.
        case.thread.return_value.start.side_effect = lambda: quick._session.ready.set()
        case.assertTrue(quick.start())
        case.thread.return_value.start.side_effect = None
        icon = tray._make_icon(quick._session)
        ui._update_tray()

        def menu():
            return {item.value("text"): item for item in icon.menu}

        def click(*labels):
            for label in labels:
                item = menu()[label]
                case.assertTrue(item.value("enabled"))
                item.action(icon, item)

        yield case, ui, menu, click


class PortableModes(unittest.TestCase):
    def test_act_then_guide_in_one_poll_previews_the_next_voice_command(self):
        for system in SYSTEMS:
            with self.subTest(system=system), preview(system) as (case, ui, menu, click):
                case.root.state.return_value = "iconic"
                click("Listen")
                ui._poll()
                callbacks = case.mic.call_args.kwargs
                callbacks["on_status"]("Listening")
                ui._poll()
                click(ACT, GUIDE)
                self.assertFalse(ui.guide.get())
                ui._poll()
                self.assertTrue(menu()[GUIDE].value("checked"))
                self.assertTrue(ui.voice_token.guide)
                callbacks["text_callback_for_turn"]()("open calculator" if system == "wayland" else "type sample")
                ui._poll()
                self.assertTrue(ui.current.guide)
                gui._execute(ui.desktop, ui.current, ui.events)
                ui._poll()
                self.assertIn("Step shown", ui.recent[0])
                ui.desktop.launch.assert_not_called()
                ui.desktop.type_text.assert_not_called()
                case.root.deiconify.assert_not_called()

    def test_window_selection_and_stop_retire_queued_modes_but_allow_fresh_clicks(self):
        for system in SYSTEMS:
            with self.subTest(system=system), preview(system) as (case, ui, menu, click):
                click(GUIDE, ACT)
                ui._poll()
                self.assertTrue(menu()[ACT].value("checked"))
                click(GUIDE, ACT)
                case.keys["<Alt-g>"](None)
                ui._poll()
                self.assertTrue(ui.guide.get())
                click(ACT)
                case.keys["<Alt-g>"](None)  # Reselect the same mode.
                ui._poll()
                self.assertTrue(ui.guide.get())
                click("Stop", ACT)
                ui._poll()
                self.assertTrue(ui.guide.get())
                click(ACT)
                ui._poll()
                self.assertFalse(ui.guide.get())
                click(GUIDE)
                ui._stop()
                ui._poll()
                self.assertFalse(ui.guide.get())
                ui._stop_tray()
                click(GUIDE)
                self.assertTrue(ui.events.empty())

    def test_wayland_offers_act_and_guide_and_rejects_old_background_events(self):
        with preview("wayland") as (case, ui, menu, click):
            choices = {c.kwargs["text"] for c in case.tk.Radiobutton.call_args_list}
            self.assertEqual(choices, {"Act", GUIDE})
            self.assertNotIn("Background", menu())
            self.assertNotIn(tray.PACE_LABEL, menu())
            self.assertNotIn("<Alt-b>", case.keys)
            self.assertNotIn("Alt+B", ui.output.insert.call_args.args[1])
            click(GUIDE)
            ui._poll()
            ui.providers.configure.assert_called_with(state="readonly")
            case.tray_factory.call_args.args[0]("background")
            ui._poll()
            ui._select_mode(False, True)
            self.assertEqual(ui.selected_mode.get(), "guide")
            self.assertTrue(ui.guide.get())
            self.assertFalse(ui.background_mode)
            self.assertTrue(ui._submit("new tab", False))
            self.assertTrue(ui.current.guide)
            case.background.assert_not_called()
            case.minimize.assert_not_called()
            case.root.lift.assert_not_called()

    def test_background_then_guide_cancels_scan_and_preserves_armed_pace(self):
        for system in ("win32", "x11"):
            with self.subTest(system=system), preview(system) as (case, ui, menu, click):
                self.assertIn("<Alt-b>", case.keys)
                click(tray.PACE_LABEL, "Background", GUIDE)
                ui._poll()
                scan = case.background.call_args.args[2]
                self.assertTrue(scan.is_set())
                ui._event("editors", scan, [(object(), "Practice")])
                self.assertFalse(ui.editors)
                self.assertTrue(ui.guide.get())
                self.assertFalse(menu()[tray.PACE_LABEL].value("enabled"))
                click(ACT)
                ui._poll()
                self.assertTrue(menu()[tray.PACE_LABEL].value("checked"))
                self.assertTrue(menu()[tray.PACE_LABEL].value("enabled"))

    def test_setup_only_advertises_available_shortcuts(self):
        for system in SYSTEMS:
            with self.subTest(system=system), preview(system) as (case, ui, _, _):
                case.tk.ttk.Notebook.return_value.index.return_value = 0
                with patch.dict(sys.modules, {"tkinter": case.tk}):
                    ui._open_setup()
                labels = [c.kwargs.get("text", "") for c in case.tk.Label.call_args_list]
                self.assertTrue(any("Alt+G" in text for text in labels))
                self.assertEqual(any("Alt+B" in text for text in labels), system != "wayland")
