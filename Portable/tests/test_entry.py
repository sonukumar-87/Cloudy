"""Entry points and launch-only desktops. No model, window, mic or network."""
import io
import json
import sys
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import Mock, patch
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cloudy_portable import __main__ as app, engine


class Entry(unittest.TestCase):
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
        grab.assert_called_once_with()
        desktop.click.assert_not_called()
        desktop.active.assert_not_called()
        self.assertEqual(planner.next.call_args.args[1:4], ('', (), b'one'))
