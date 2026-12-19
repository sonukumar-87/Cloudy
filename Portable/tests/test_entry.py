"""Entry points and launch-only desktops. No model, window, mic or network."""
import io
import json
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import Mock, patch
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cloudy_portable import __main__ as app, engine


class Entry(unittest.TestCase):
    def test_missing_tk_reports_setup_instead_of_a_traceback(self):
        with patch.object(app, "desktop", return_value=Mock()), redirect_stderr(io.StringIO()) as errors, \
                patch("cloudy_portable.gui.run", side_effect=RuntimeError("local details")):
            self.assertEqual(app.main([]), 2)
        self.assertIn("Tk support", errors.getvalue())
        self.assertNotIn("local details", errors.getvalue())

    def test_expired_planning_deadline_returns_nonzero(self):
        expired = engine.Result("timeout", 0, 1, 0, "Time limit reached.")
        with patch.object(app, "desktop", return_value=Mock()), redirect_stdout(io.StringIO()) as out, \
                patch.object(app, "planner_for") as planner, patch.object(engine.Engine, "run", return_value=expired):
            self.assertEqual(app.main(["--run", "what is this?", "--provider", "ollama"]), 1)
        self.assertEqual(json.loads(out.getvalue())["outcome"], "timeout")
        planner.return_value.close.assert_called_once()

    def test_plan_only_never_opens_desktop(self):
        with patch.object(app, 'desktop', side_effect=AssertionError), redirect_stdout(io.StringIO()) as out:
            self.assertEqual(app.main(['--plan', 'Open Chrome then open a new tab']), 0)
        result = json.loads(out.getvalue())
        self.assertEqual(result['route'], 'native')
        self.assertEqual([c['value'] for c in result['actions']], ['chrome', 'new_tab'])

    def test_local_request_never_requires_planner_or_images(self):
        desktop = Mock()
        desktop.launch_only.return_value = True
        with patch.object(app, 'desktop', return_value=desktop), redirect_stdout(io.StringIO()) as out, \
                patch.object(app, 'planner_for', side_effect=AssertionError):
            self.assertEqual(app.main(['--run', 'Open Chrome', '--provider', 'openai', '--visual']), 0)
        result = json.loads(out.getvalue())
        self.assertEqual((result['calls'], result['captures'], result['actions']), (0, 0, 1))
        desktop.launch.assert_called_once_with('chrome')
        desktop.active.assert_not_called()

    def test_openrouter_cli_is_explicit_and_native_actions_stay_local(self):
        desktop = Mock()
        desktop.launch_only.return_value = False
        desktop.active.return_value = "editor"
        desktop.identity.return_value = ("editor", 100, 101)
        planner = Mock()
        planner.next.return_value = '{"action":"done","value":"Ready"}'
        with patch.object(app, 'desktop', return_value=desktop), \
                patch.object(app, 'planner_for', return_value=planner) as factory:
            with redirect_stdout(io.StringIO()) as out:
                self.assertEqual(app.main(['--run', 'type sample', '--provider', 'openrouter', '--visual']), 0)
            factory.assert_not_called()
            desktop.type_text.assert_called_once_with('sample', expected='editor')
            self.assertEqual(json.loads(out.getvalue())['captures'], 0)
            with redirect_stdout(io.StringIO()) as out:
                self.assertEqual(app.main(['--run', 'Explain this', '--provider', 'openrouter',
                                           '--model', 'vendor/model']), 0)
            factory.assert_called_once_with('openrouter', 'vendor/model')
            planner.next.assert_called_once()
            self.assertIsNone(planner.next.call_args.args[3])
            self.assertEqual(json.loads(out.getvalue())['outcome'], 'answer')
            planner.close.assert_called_once_with()

    def test_wayland_does_not_partially_execute_or_probe_input(self):
        desktop, planner = Mock(), Mock()
        desktop.launch_only.return_value = True
        runner = engine.Engine(desktop, planner=planner, visual=True)
        for goal in ('Open Chrome then new tab', 'open a new tab', 'click the box'):
            self.assertEqual(runner.run(goal).outcome, 'changed')
        desktop.launch.assert_not_called()
        desktop.active.assert_not_called()
        planner.next.assert_not_called()

    def test_wayland_guide_gets_one_portal_image_and_cannot_click(self):
        desktop, planner = Mock(), Mock()
        desktop.launch_only.return_value = True
        planner.next.return_value = '{"action":"click","x":30,"y":200}'
        with patch.object(engine, 'portal_frame', return_value=b'one') as grab:
            result = engine.Engine(desktop, planner=planner, visual=True, guide=True).run('click the box')
        self.assertEqual((result.outcome, result.calls, result.captures, result.actions), ('guide', 1, 1, 0))
        grab.assert_called_once_with(planner.next.call_args.args[-1])
        desktop.click.assert_not_called()
        desktop.active.assert_not_called()
        self.assertEqual(planner.next.call_args.args[1:4], ('', (), b'one'))
