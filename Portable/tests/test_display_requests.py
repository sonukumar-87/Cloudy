"""Offline checks for exact window recipients and display destinations."""

import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from cloudy_portable import commands
    from cloudy_portable.commands import Action, LAYOUTS, decode_action, local_plan, request_shape


class DisplayRequestTests(unittest.TestCase):
    def assert_move(self, request, layout, target=""):
        self.assertEqual(local_plan(request), (Action("window", layout, target),))
        self.assertEqual(request_shape(request), "native")

    def assert_unmatched(self, *requests):
        for request in requests:
            with self.subTest(request=request):
                self.assertIsNone(local_plan(request))
                self.assertEqual(request_shape(request), "planner")

    def test_physical_directions_require_a_display_noun(self):
        for noun in ("display", "monitor", "screen"):
            for layout, forms in (
                ("left_display", ("left {}", "{} on the left", "{} to the left")),
                ("right_display", ("right {}", "{} on the right", "{} to the right")),
                ("above_display", ("upper {}", "above {}", "{} above")),
                ("below_display", ("lower {}", "below {}", "{} below")),
            ):
                for form in forms:
                    destination = form.format(noun)
                    with self.subTest(destination=destination):
                        self.assert_move(f"Move the active window to the {destination}", layout)
        self.assert_unmatched("move it above", "put the window below", "move left",
                              "move to the right monitor", "move this screen to the right",
                              "move this monitor above", "move this left display",
                              "move this lower screen", "move the display on the left")

    def test_tiling_stays_distinct_from_a_physical_move(self):
        for side in ("left", "right"):
            for suffix in ("", " half", " side", " half of the screen", " side of the display",
                           " half of the monitor"):
                with self.subTest(side=side, suffix=suffix):
                    self.assert_move(f"Put it on the {side}{suffix}", side)
            self.assert_move(f"Move this to the {side} screen", side + "_display")
            self.assertNotEqual(LAYOUTS[side], LAYOUTS[side + "_display"])

    def test_ordered_and_primary_displays_keep_their_meanings(self):
        for direction, layout in (("previous", "previous_display"), ("next", "next_display"),
                                  ("other", "other_display"), ("main", "main_display"),
                                  ("primary", "main_display")):
            for noun in ("monitor", "display", "screen"):
                with self.subTest(direction=direction, noun=noun):
                    self.assert_move(f"Send it to the {direction} {noun}", layout)

    def test_other_monitor_is_distinct_from_next_and_preserves_recipient(self):
        self.assertEqual(local_plan("Move the Firefox window to the other monitor then move it to the next display"),
                         (Action("window", "other_display", "firefox"), Action("window", "next_display")))
        self.assert_unmatched("move it to the other monitor or the next one",
                              "move it to the other screen 2", "move the other window to the other monitor")

    def test_named_recipients_and_long_windows_editor_alias(self):
        self.assert_move("Hey Cloudy, could you move the Google Chrome window onto the monitor above?",
                         "above_display", "chrome")
        self.assert_move("Place Microsoft Edge on the screen below, please.", "below_display", "edge")
        self.assert_move("Send the file explorer window to the display on the left", "left_display", "files")
        request = "Move the Visual Studio Code window to the next display"
        with patch.dict(commands.NAMES, commands._editor_names("win32")):
            self.assert_move(request, "next_display", "editor")
            self.assert_move("Move the Visual Studio Code window to the right monitor", "right_display", "editor")
            self.assert_move("Center the Visual Studio Code window", "center", "editor")
            self.assert_move("Move the Windows Notepad window to the left display", "left_display", "notes")
        with patch.dict(commands.NAMES, commands._editor_names("linux")):
            commands.NAMES.pop("visual studio code", None)
            self.assert_unmatched(request)
            self.assert_move("Move the Note Pad window to the left display", "left_display", "editor")

    def test_no_guesses_for_numbers_unrelated_targets_or_negation(self):
        self.assert_unmatched(
            "move the window to display 2", "move it to monitor #1", "send Chrome to the second screen",
            "move it to the left display 3", "move it to the monitor above display one",
            "move the terminal window to the left monitor", "move my cursor to the right screen",
            "move the Chrome tab to the monitor above", "move all windows to the screen below",
            "move the unknown editor window to the right display", "move it to the left desktop",
            "do not move it to the left monitor", "Cloudy, please don't move Chrome to the screen below",
            "move it to the monitor above only if empty", "move it to the right screen, not the left",
            '"move it to the monitor above"',
        )

    def test_ambiguous_or_unrecognized_clauses_reject_the_whole_chain(self):
        self.assert_unmatched(
            "move it to the left or right screen", "move it to the upper right monitor",
            "move it to the display above and below", "move Chrome and Firefox to the left display",
            "move the window to the left half of the right monitor",
            "move it to the left display then don't move it to the right display",
            "move it to the right display and explain the screen", "save then move it to monitor 2",
        )
        self.assertEqual(local_plan("Move Chrome to the left display then tile it on the right half"), (
            Action("window", "left_display", "chrome"), Action("window", "right")))
        literal = "Move Chrome to the left display then save"
        self.assertEqual(local_plan("Type " + literal), (Action("type", literal),))

    def test_only_canonical_layout_ids_are_accepted_in_planner_actions(self):
        for direction in ("left", "right", "above", "below", "other"):
            layout = direction + "_display"
            self.assertIn(direction, LAYOUTS[layout])
            self.assertIn("display", LAYOUTS[layout])
            reply = json.dumps({"action": "window", "value": layout})
            for visual in (False, True):
                self.assertEqual(decode_action(reply, visual), Action("window", layout))
        for bad in ("left monitor", "display_2", "left_display then save", "upper_display"):
            with self.subTest(value=bad), self.assertRaises(ValueError):
                decode_action(json.dumps({"action": "window", "value": bad}), True)


if __name__ == "__main__":
    unittest.main()
