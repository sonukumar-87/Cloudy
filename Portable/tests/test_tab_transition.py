"""Native browser chains through the real engine and two offline input adapters."""

from contextlib import ExitStack, nullcontext
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch


_tests = Path(__file__).resolve().parent
with patch.object(sys, "path", [str(_tests), str(_tests.parent), *sys.path]):
    from cloudy_portable.engine import Engine
    from test_linux import FakeX, linux
    from test_windows import fake_api, w


_SWITCHES = ("New Tab", "Next Tab")
_PLATFORMS = ("Windows", "X11")
_X_KEYS = {"t": (28, 0), "Tab": (23, 0), "w": (25, 0)}


def _chord(platform, command):
    if platform == "Windows":
        key = {"New Tab": ord("T"), "Next Tab": 9, "Close Tab": ord("W")}[command]
        return [(17, 0), (key, 0), (key, 2), (17, 2)]  # Ctrl down through Ctrl up
    key = {"New Tab": 28, "Next Tab": 23, "Close Tab": 25}[command]
    return [(2, key, 4), (3, key, 4)]  # X11 press and release with ControlMask


def _run(platform, request, *, guide=False, change_child=False):
    with ExitStack() as stack:
        if platform == "Windows":
            stack.enter_context(patch.object(w, "_dll", side_effect=AssertionError("native Win32")))
            desktop = w.Desktop()
            backend = desktop._api = fake_api()
            backend.image = backend.default  # Chrome
        else:
            backend = FakeX()  # Firefox
            stack.enter_context(patch.object(linux, "_library", side_effect=AssertionError("native X11")))
            stack.enter_context(patch.object(linux, "_connect", return_value=nullcontext(backend)))
            stack.enter_context(patch.object(linux, "_keyboard", return_value=nullcontext((_X_KEYS, Mock()))))
            desktop = linux.Desktop()
            desktop.launch_only = lambda: False

        desktop.launch = Mock(side_effect=AssertionError("unexpected app launch"))
        shortcut = desktop.shortcut

        def deliver(*args, **kwargs):
            shortcut(*args, **kwargs)
            if change_child:
                # A different control can gain focus without any tab changing.
                backend.focus += 1

        desktop.shortcut = deliver
        planner = Mock(spec_set=["next"])
        planner.next.side_effect = AssertionError("unexpected planner request")
        grab = Mock(side_effect=AssertionError("unexpected capture"))
        result = Engine(desktop, guide=guide, planner=planner, grab=grab, settle=0).run(request)
        if platform == "Windows":
            events = [(item.key.vk, item.key.flags) for batch in backend.inject.call_args_list
                      for item in batch.args[1]]
        else:
            events = [(event[0], event[1], event[11]) for event in backend.events()]
        return result, events


class TabTransitionTests(unittest.TestCase):
    def test_unconfirmed_tab_transition_blocks_dependent_close(self):
        for platform in _PLATFORMS:
            for switch in _SWITCHES:
                for change_child in (False, True):
                    with self.subTest(platform=platform, switch=switch, change_child=change_child):
                        result, events = _run(platform, switch + " then close tab", change_child=change_child)
                        # Refusing before dispatch is safe too. Never replay or post Ctrl+W.
                        self.assertIn((result.outcome, result.actions, events),
                                      [("unverified", 0, []), ("unverified", 1, _chord(platform, switch))])
                        self.assertEqual((result.calls, result.captures), (0, 0))

    def test_guide_previews_tab_chain_without_posting_either_chord(self):
        for platform in _PLATFORMS:
            for switch in _SWITCHES:
                with self.subTest(platform=platform, switch=switch):
                    result, events = _run(platform, switch + " then close tab", guide=True)
                    self.assertEqual(events, [])
                    self.assertEqual((result.outcome, result.actions, result.calls, result.captures),
                                     ("guide", 0, 0, 0))
                    self.assertIn(switch.lower(), result.text.lower())
                    self.assertIn("close tab", result.text.lower())

    def test_standalone_tab_shortcut_is_sent_once(self):
        for platform in _PLATFORMS:
            for command in (*_SWITCHES, "Close Tab"):
                with self.subTest(platform=platform, command=command):
                    result, events = _run(platform, command)
                    self.assertEqual(events, _chord(platform, command))
                    self.assertEqual((result.outcome, result.actions, result.calls, result.captures),
                                     ("sent", 1, 0, 0))


if __name__ == "__main__":
    unittest.main()
