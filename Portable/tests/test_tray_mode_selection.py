"""Exercise the real tray queue and window bindings without a desktop or audio."""

from contextlib import ExitStack, contextmanager
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
    import test_gui
    from cloudy_portable import gui, tray


@contextmanager
def preview(platform):
    with patch.object(sys, "platform", platform), ExitStack() as cleanup:
        fixture = test_gui.Preview()
        cleanup.callback(fixture.doCleanups)
        fixture.setUp()
        fixture.mic.return_value.is_running = True
        emit = fixture.tray_factory.call_args.args[0]
        quick = fixture.ui.tray = tray.QuickTray(emit, foreground=True)
        cleanup.callback(quick.stop)
        session = quick._session = tray._Session(emit, quick._state, foreground=True)
        session.ready.set()

        def click(name):
            session.action(name)(None, None)

        yield fixture, click


class TrayModeSelectionTests(unittest.TestCase):
    def test_reselect_guide_as_job_finishes_keeps_next_voice_turn_in_guide(self):
        for platform in ("win32", "linux"):
            for older in ("guide", "foreground"):
                with self.subTest(platform=platform, older=older), preview(platform) as (fixture, click):
                    ui = fixture.ui
                    editor = Mock(spec=("active", "type_text"))
                    editor.active.return_value = "editor"
                    click("guide")
                    click("mic")
                    ui._poll()
                    token = ui.voice_token
                    callbacks = fixture.mic.call_args.kwargs
                    callbacks["on_status"]("Listening")

                    def voice_job():
                        callbacks["text_callback_for_turn"]()("Type sample")
                        ui._poll()
                        self.assertIsNotNone(ui.current)
                        gui._execute(editor, ui.current, ui.events)

                    voice_job()
                    # Completion and the older tray action both await the next Tk poll.
                    click(older)
                    fixture.keys["<Alt-g>"](None)
                    ui._poll()
                    self.assertIn("Step shown", ui.recent[0])
                    self.assertIs(ui.voice_token, token)
                    self.assertTrue(ui.listening)
                    voice_job()
                    ui._poll()
                    editor.type_text.assert_not_called()
                    self.assertEqual(ui.selected_mode.get(), "guide")
                    self.assertTrue(ui.tray._state.guide)
                    self.assertIn("Step shown", ui.recent[0])

    def test_reselect_act_preserves_draft_and_queued_mic_actions(self):
        for platform in ("win32", "linux"):
            with self.subTest(platform=platform), preview(platform) as (fixture, click):
                ui = fixture.ui
                fixture.edit_draft("Type later")
                click("background")
                click("mic")
                fixture.keys["<Alt-a>"](None)
                ui._poll()
                self.assertEqual(ui.selected_mode.get(), "act")
                fixture.mic.assert_called_once()
                fixture.mic.call_args.kwargs["on_status"]("Listening")
                ui._poll()
                click("guide")
                click("mic")
                fixture.keys["<Alt-a>"](None)
                ui._poll()
                self.assertTrue(ui.stopping_mic)
                self.assertEqual(ui.selected_mode.get(), "act")
                self.assertEqual(ui.draft.get(), "Type later")
                ui.entry.delete.assert_not_called()
                self.assertIsNone(ui.current)
                click("guide")
                ui._poll()
                self.assertTrue(ui.guide.get())

    def test_reselect_background_keeps_the_selected_document_until_submit(self):
        for platform in ("win32", "linux"):
            with self.subTest(platform=platform), preview(platform) as (fixture, click):
                ui = fixture.ui
                fixture.keys["<Alt-b>"](None)
                document = object()
                ui._event("editors", ui.target_scan, [(document, "Practice")])
                ui.editor_box.current.return_value = 0
                fixture.edit_draft("Type sample")
                click("background")
                fixture.keys["<Alt-b>"](None)
                ui._poll()
                self.assertTrue(ui.background_mode and ui.tray._state.background)
                self.assertIs(ui._selected_editor(), document)
                fixture.background.assert_called_once()
                self.assertEqual(ui.draft.get(), "Type sample")
                self.assertIsNone(ui.current)
                ui._typed()
                self.assertIs(ui.current.target, document)
                fixture.minimize.assert_not_called()


if __name__ == "__main__":
    unittest.main()
