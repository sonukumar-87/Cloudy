"""Offline command, dispatch and capture tests. All desktop effects are mocks."""

from concurrent.futures import ThreadPoolExecutor
import json
import struct
import zlib
from pathlib import Path
import sys
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch

# Also works with isolated unittest discovery from outside Portable.
with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from cloudy_portable import commands, engine
    from cloudy_portable.commands import Action, decode_action, local_plan, request_shape


def reply(kind, value):
    return json.dumps({"action": kind, "value": value})


GOAL = "Help me work through this task."
CLICK = '{"action":"click","x":250,"y":750}'
DONE = reply("done", "Finished")


def page_frame(offset, seed=17):
    """Small, in-memory grayscale page with fixed chrome and unique rows."""
    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))
    width, height = 64, 160
    raw = bytearray()
    for row in range(height):
        y = row - offset
        raw.append(0)
        raw.extend((234 if row < 12 or row > height - 12 else
                    (y * y * seed + (x // 8 + 1) * (y * 7 + seed)) % 256 for x in range(width)))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(raw))) + chunk(b"IEND", b""))


class LocalGrammarTests(unittest.TestCase):
    def test_exact_requests_with_address_aliases_and_punctuation(self):
        for text, action in (
            ("Hey, Cloudy, could you please open the file explorer app for me?", Action("launch", "files")),
            ("OKAY, launch Mozilla Firefox, thanks!", Action("launch", "firefox")),
            ("Start the webcam", Action("launch", "camera")),
            ("in Google Chrome, open another tab", Action("key", "new_tab", "chrome")),
            ("go to the previous tab in Microsoft Edge", Action("key", "previous_tab", "edge")),
            ("In Firefox focus the address bar", Action("key", "location", "firefox")),
            ("Open a tab in web browser", Action("key", "new_tab", "browser")),
            ("Press  Backspace.", Action("key", "backspace")),
            ("draw an arrow on screen", Action("draw", "arrow")),
            ("clear the drawing", Action("draw", "clear")),
            ("Open terminal", Action("launch", "terminal")),
        ):
            with self.subTest(text=text):
                self.assertEqual(local_plan(text), (action,))
                self.assertEqual(request_shape(text), "native")

    def test_editor_aliases_follow_the_platform_adapter_in_launch_and_placement(self):
        for platform, app in (("win32", "notes"), ("linux", "editor")):
            with patch.dict(commands.NAMES, commands._editor_names(platform)):
                self.assertEqual(local_plan("Open Notepad"), (Action("launch", app),))
                self.assertEqual(local_plan("Move Note Pad to the left"), (Action("window", "left", app),))
                if platform == "win32":
                    self.assertEqual(local_plan("Open VS Code"), (Action("launch", "editor"),))
                    self.assertEqual(local_plan("Open Windows Notepad"), (Action("launch", "notes"),))
        self.assertEqual(local_plan("Open Notepad")[0].value, "notes" if sys.platform == "win32" else "editor")

    def test_one_unknown_clause_rejects_the_entire_chain(self):
        for text in (
            'He said "open a new tab"', '"open Chrome"', "don't open Chrome",
            "open two tabs", "close the next tab in Notes", "new tab in Firefox in Chrome",
            "open Chrome then tell me why", "save or undo", "stop then copy",
            "open terminal and press enter", "copy then launch terminal",
            "paste\nthen save", "open chrome --profile", "draw a square", "type   ",
        ):
            with self.subTest(text=text):
                self.assertIsNone(local_plan(text))
                self.assertEqual(request_shape(text), "planner")

    def test_chains_preserve_order_and_enforce_the_clause_limit(self):
        text = "launch Chrome, and then open a tab, then scroll up and draw a circle then clear drawings"
        self.assertEqual(local_plan(text), (
            Action("launch", "chrome"), Action("key", "new_tab"), Action("scroll", "4"),
            Action("draw", "circle"), Action("draw", "clear")))
        eight = " then ".join(["undo"] * 8)
        self.assertEqual(local_plan(eight), (Action("key", "undo"),) * 8)
        self.assertIsNone(local_plan(eight + " then undo"))

    def test_literal_type_keeps_case_spaces_punctuation_and_command_words(self):
        for literal in ('  “Hello” and then Press Enter!  ', "cancel task", "Café ☕ for me, thanks!",
                        "a" * 507):
            self.assertEqual(local_plan("TyPe " + literal), (Action("type", literal),))
        self.assertIsNone(local_plan("type one\ntwo"))
        self.assertIsNone(local_plan("type " + "a" * 508))

    def test_navigation_counts_expand_before_the_eight_step_limit(self):
        for request, expected in (
            ("Cloudy, press left three times.", ("left",) * 3),
            ("press Tab twice then Enter", ("tab", "tab", "enter")),
            ("press the down arrow key 3 times, then right", ("down",) * 3 + ("right",)),
            ("press up twice, then down four times", ("up",) * 2 + ("down",) * 4),
            ("press right arrow eight times", ("right",) * 8),
            ("zoom in twice and then zoom out once", ("zoom_in", "zoom_in", "zoom_out")),
        ):
            with self.subTest(request=request):
                self.assertEqual(local_plan(request), tuple(Action("key", key) for key in expected))
        self.assertEqual(local_plan("Type press left twice then enter"),
                         (Action("type", "press left twice then enter"),))

    def test_counts_cannot_broaden_an_ambiguous_or_unsupported_request(self):
        for text in ("press tab eight times then enter", "press down 0 times", "press left 2.5 times",
                     "press down -2 times", "press enter twice", "press delete 3 times", "paste twice",
                     "open Chrome twice", "press tab twice then delete", "press left two times or three",
                     "press left twice then explain the result", "press right then then down", "left twice",
                     "press tab twice in Notes", "press left twice in Firefox in Chrome",
                     "do not press left twice", "zoom out twice then enter", "open Chrome then enter"):
            with self.subTest(text=text):
                self.assertIsNone(local_plan(text))

    def test_request_limits_precede_routing(self):
        self.assertEqual(request_shape("x" * 4096), "planner")
        for text in ("", " \t\n", "type one\0two", "x" * 4097):
            with self.subTest(size=len(text)), self.assertRaises(ValueError):
                request_shape(text)


class PlannerActionTests(unittest.TestCase):
    def test_valid_actions_preserve_text_and_restrict_scroll_units(self):
        for kind, value in (("key", "new_tab"), ("key", "select_all"), ("launch", "editor"),
                            ("draw", "clear"), ("done", "Ça marche"), ("ask", "Which one?"),
                            ("type", "  Keep this!  "), ("type", "é" * 512),
                            *(("scroll", n) for n in ("-4", "-1", "1", "4"))):
            with self.subTest(kind=kind, value=value):
                self.assertEqual(decode_action(reply(kind, value), False), Action(kind, value))

    def test_only_one_bounded_json_object_and_no_duplicate_fields(self):
        valid = reply("key", "undo")
        self.assertEqual(decode_action(valid.ljust(8192), False), Action("key", "undo"))
        for raw in (None, b"{}", "", "not JSON", "null", "[]", "true", "{}", valid + valid,
                    valid.ljust(8193), "[" * 2000 + "]" * 2000,
                    '{"action":"key","action":"key","value":"undo"}',
                    r'{"action":"key","value":"copy","\u0076alue":"undo"}',
                    '{"action":"key","value":"undo","target":"chrome"}',
                    '{"action":"key","value":["undo"]}', '{"action":"key"}'):
            with self.subTest(sample=str(raw)[:60]), self.assertRaises(ValueError):
                decode_action(raw, True)

    def test_planner_cannot_inherit_local_only_commands_or_supply_paths(self):
        for kind, values in {
            "launch": ("terminal", "Google Chrome", "/bin/app", "chrome --arg", "missing"),
            "key": ("copy", "paste", "delete", "backspace", "close_tab", "ctrl+t", "NEW_TAB"),
            "scroll": ("0", "+1", "-2", "100", 1, True),
            "draw": ("text", "square"), "stop": ("",), "unknown": ("undo",),
        }.items():
            for value in values:
                with self.subTest(kind=kind, value=value), self.assertRaises(ValueError):
                    decode_action(reply(kind, value), True)

    def test_text_fields_reject_controls_blanks_and_overlong_padding(self):
        for kind in ("type", "ask", "done"):
            for value in ("", "   ", "x\n", "\t", "a\0b", "a\u200bb", "a" * 513, "x" + " " * 512, None):
                with self.subTest(kind=kind, value=value), self.assertRaises(ValueError):
                    decode_action(reply(kind, value), True)

    def test_click_needs_current_image_and_two_integer_coordinates(self):
        with self.assertRaises(ValueError):
            decode_action(CLICK, False)
        for x, y in ((0, 1000), (1000, 0), (500, 501)):
            raw = json.dumps(dict(action="click", x=x, y=y))
            self.assertEqual(decode_action(raw, True), Action("click", x=x, y=y))
        for delta in ({"x": True}, {"y": False}, {"x": -1}, {"y": 1001}, {"x": 1.0},
                      {"y": "2"}, {"x": None}, {"value": "extra"}, {"action": "move"}):
            with self.subTest(delta=delta), self.assertRaises(ValueError):
                decode_action(json.dumps({"action": "click", "x": 2, "y": 3, **delta}), True)


class VirtualStop(threading.Event):
    """Advance virtual time on waits, including focus polling and settling."""

    def __init__(self):
        super().__init__()
        self.now = 0.0
        self.on_wait = None

    def wait(self, timeout=0):
        if timeout and not self.is_set():
            self.now += timeout
            if self.on_wait:
                self.on_wait()
        return self.is_set()


class DispatchTests(unittest.TestCase):
    def setUp(self):
        self.stop = VirtualStop()
        clock = patch.object(engine, "time", SimpleNamespace(monotonic=lambda: self.stop.now))
        clock.start()
        self.addCleanup(clock.stop)
        self.desktop = Mock(spec_set=["launch_only", "active", "identity", "window_inventory", "bounds", "launch",
                                     "shortcut", "scroll", "type_text", "click", "arrange"])
        self.desktop.launch_only.return_value = False
        self.desktop.active.return_value = "chrome"
        self.desktop.identity.return_value = (11, 12)
        self.desktop.window_inventory.return_value = frozenset({11})
        self.desktop.bounds.return_value = (-240, 50, 201, 101)
        self.planner = Mock(spec_set=["next"])
        self.planner.next.side_effect = AssertionError("Unexpected planner call")
        self.grab = Mock(return_value=b"fixture frame")
        self.draw = Mock()
        self.status = Mock()

    def dispatch(self, goal=GOAL, **options):
        args = dict(planner=self.planner, grab=self.grab, draw=self.draw, status=self.status)
        return engine.Engine(self.desktop, **{**args, **options}).run(goal, self.stop)

    def check_result(self, result, outcome, actions=0, calls=0, captures=0):
        self.assertEqual((result.outcome, result.actions, result.calls, result.captures),
                         (outcome, actions, calls, captures), result.text)

    def effects(self):
        return [c for c in self.desktop.method_calls
                if c[0] in {"launch", "shortcut", "type_text", "scroll", "click", "arrange"}]

    def test_cancel_between_characters_is_not_hidden_by_a_generic_stop(self):
        self.desktop = Mock(spec_set=["active", "identity", "type_text",
                                      "supports_typing_cancel", "launch_only"])
        self.desktop.launch_only.return_value = False
        self.desktop.active.return_value = "editor"
        self.desktop.identity.return_value = ("editor", 1, 2)
        self.desktop.supports_typing_cancel = True
        for deadline in (True, False):
            with self.subTest(deadline=deadline):
                self.stop.clear()

                def text(value, *, expected, cancel):
                    self.assertIs(cancel.event, self.stop)
                    self.assertEqual(expected, "editor")
                    if deadline:
                        self.stop.now = cancel.deadline
                    else:
                        self.stop.set()
                    self.assertTrue(cancel.is_set())
                    raise InterruptedError(value)

                self.desktop.type_text.side_effect = text
                result = self.dispatch("Type fixture-content")
                self.check_result(result, "timeout" if deadline else "stopped")
                self.assertTrue(result.typing_started)
                self.assertEqual(result.text, engine.EDIT_WARNING)
                self.assertNotIn("fixture-content", str(result))
                self.grab.assert_not_called()

    def test_stop_during_last_dispatch_preserves_completed_count_and_edit_warning(self):
        self.desktop.active.return_value = "editor"
        self.desktop.type_text.side_effect = lambda *args, **kw: self.stop.set()
        result = self.dispatch("Type fixture-content")
        self.check_result(result, "stopped", actions=1)
        self.assertEqual(result.text, engine.EDIT_WARNING)
        self.assertNotIn("fixture-content", str(result))

    def test_lost_focus_during_typing_never_suggests_a_blind_retry(self):
        self.desktop.active.return_value = "editor"
        self.desktop.type_text.side_effect = RuntimeError("private content")
        result = self.dispatch("Type fixture-content")
        self.check_result(result, "failed")
        self.assertEqual(result.text, engine.EDIT_WARNING)
        self.assertNotIn("private", str(result))

    def test_planner_cannot_verify_typing_from_a_delivery_ack_or_static_view(self):
        self.desktop.active.return_value = "notes"
        for visual in (False, True):
            with self.subTest(visual=visual):
                self.planner.next.side_effect = [reply("type", "test"), DONE]
                result = self.dispatch(visual=visual)
                self.check_result(result, "unverified", actions=1, calls=2, captures=2 if visual else 0)
                self.assertNotIn("Finished", result.text)
                self.assertTrue(result.typing_started)

    def test_blank_plan_mid_task_reobserves_once_without_repeating_input(self):
        self.grab.side_effect = [b"before", b"loading", b"ready"]
        self.planner.next.side_effect = [CLICK, engine.EmptyPlan("Blank"), DONE]
        result = self.dispatch(visual=True)
        self.check_result(result, "answer", actions=1, calls=3, captures=3)
        self.assertEqual(self.desktop.click.call_count, 1)
        before, after = self.planner.next.call_args_list[1:]
        self.assertEqual(before.args[:3], after.args[:3])
        self.assertEqual(after.args[3], b"ready")

    def test_blank_recovery_cannot_click_the_same_pixel_with_different_coordinates(self):
        self.desktop.bounds.return_value = (-320, 50, 320, 200)
        self.grab.side_effect = [b"initial", b"loading", b"ready", b"unexpected"]
        self.planner.next.side_effect = ['{"action":"click","x":500,"y":500}', engine.EmptyPlan("Blank"),
                                         '{"action":"click","x":501,"y":500}', DONE]
        self.check_result(self.dispatch(visual=True), "ask", actions=1, calls=3, captures=3)
        self.desktop.click.assert_called_once_with(-160, 150, expected="chrome")

    def test_adjacent_clicks_are_distinct_but_unchanged_pixels_cannot_cycle(self):
        self.desktop.bounds.return_value = (0, 0, 320, 200)
        self.planner.next.side_effect = ['{"action":"click","x":500,"y":500}',
                                         '{"action":"click","x":504,"y":500}',
                                         '{"action":"click","x":501,"y":500}', DONE]
        self.check_result(self.dispatch(visual=True), "ask", actions=2, calls=3, captures=3)
        self.assertEqual(self.desktop.click.call_args_list,
                         [call(160, 100, expected="chrome"), call(161, 100, expected="chrome")])

    def test_no_retry_for_first_blank_text_only_or_provider_error(self):
        for visual, replies in [(True, [engine.EmptyPlan("Blank")]),
                                (False, [reply("scroll", "-1"), engine.EmptyPlan("Blank")]),
                                (True, [CLICK, engine.PlannerReplyError("Refusal")]),
                                (True, [CLICK, engine.EmptyPlan("Blank"), engine.EmptyPlan("Blank")])]:
            with self.subTest(visual=visual, replies=replies):
                self.planner.next.side_effect = replies
                result = self.dispatch(visual=visual)
                self.check_result(result, "failed", int(len(replies) > 1), len(replies),
                                  len(replies) if visual else 0)

    def test_blank_plan_cannot_continue_in_a_different_window(self):
        def switch(*args):
            if self.planner.next.call_count == 1:
                return CLICK
            self.desktop.identity.return_value = (11, 88)
            raise engine.EmptyPlan("Blank")
        self.planner.next.side_effect = switch
        result = self.dispatch(visual=True)
        self.check_result(result, "changed", actions=1, calls=2, captures=2)
        self.desktop.click.assert_called_once()

    def test_planner_cannot_verify_text_only_scroll_from_an_ack(self):
        self.planner.next.side_effect = [reply("scroll", "-1"), DONE]
        result = self.dispatch()
        self.check_result(result, "unverified", actions=1, calls=2)
        self.assertIn("Scroll sent", result.text)
        self.grab.assert_not_called()

    def test_visual_return_in_an_unknown_field_needs_a_handoff(self):
        self.planner.next.side_effect = [reply("key", "enter"), DONE]
        self.check_result(self.dispatch(visual=True), "changed", calls=1, captures=1)
        self.desktop.shortcut.assert_not_called()
        self.check_result(self.dispatch("press enter"), "sent", actions=1)
        self.desktop.shortcut.assert_called_once_with("enter", expected="chrome")

    def test_placement_is_local_and_never_needs_a_screenshot(self):
        result = self.dispatch("Move Chrome to the left half of the screen then move it to the next display",
                               visual=True)
        self.check_result(result, "sent", actions=2)
        self.assertEqual(self.effects(), [call.arrange("left", expected="chrome"),
                                          call.arrange("next_display", expected="chrome")])
        self.grab.assert_not_called()
        self.planner.next.assert_not_called()

    def test_display_moves_bypass_visual_planner_setup_and_capture(self):
        planner = Mock(spec_set=["prepare", "next"])
        for destination, layout in (("left display", "left_display"), ("screen on the right", "right_display"),
                                    ("monitor above", "above_display"), ("display below", "below_display"),
                                    ("other monitor", "other_display")):
            with self.subTest(destination=destination):
                self.desktop.reset_mock()
                result = self.dispatch(f"Move Chrome to the {destination}", visual=True, planner=planner)
                self.check_result(result, "sent", actions=1)
                self.assertEqual(self.effects(), [call.arrange(layout, expected="chrome")])
        self.assertFalse(planner.mock_calls)
        self.grab.assert_not_called()

    def test_display_guide_describes_other_without_inspecting_or_moving_windows(self):
        result = self.dispatch("Move Chrome to the display on the left then move it to the other monitor",
                               guide=True, visual=True)
        self.check_result(result, "guide")
        self.assertIn("display on the left", result.text)
        self.assertIn("other display", result.text)
        self.assertIn("exactly two displays", result.text)
        self.assertNotIn("next display", result.text)
        self.assertFalse(self.desktop.method_calls)
        self.planner.next.assert_not_called()
        self.grab.assert_not_called()

    def test_pointer_dispatch_pins_captured_bounds_through_native_input_lock(self):
        for method, proposal in (("click", CLICK), ("scroll", reply("scroll", "-1"))):
            with self.subTest(method=method):
                desktop = Mock(spec_set=["launch_only", "active", "identity", "bounds", "click", "scroll",
                                         "supports_pinned_input", "supports_pinned_bounds"])
                desktop.launch_only.return_value = False
                desktop.active.return_value = "chrome"
                desktop.identity.return_value = (11, 12, 13)
                desktop.bounds.return_value = (-240, 50, 201, 101)
                desktop.supports_pinned_input = desktop.supports_pinned_bounds = True
                self.planner.next.side_effect = [proposal]
                result = engine.Engine(desktop, planner=self.planner, grab=self.grab,
                                       visual=True, max_steps=1).run(GOAL, self.stop)
                self.check_result(result, "limit", actions=1, calls=1, captures=1)
                options = getattr(desktop, method).call_args.kwargs
                self.assertEqual(options.get("expected_bounds"), (-240, 50, 201, 101))
                self.assertEqual(options["identity"], (11, 12, 13))
                self.assertIs(options["cancel"].event, self.stop)
                desktop.scroll.reset_mock()
                engine.Engine(desktop).run("scroll down", self.stop)
                self.assertNotIn("expected_bounds", desktop.scroll.call_args.kwargs)

    def test_display_move_rejects_wrong_foreground_app_before_dispatch(self):
        self.desktop.active.return_value = "firefox"
        for destination in ("monitor above", "other screen"):
            with self.subTest(destination=destination):
                result = self.dispatch(f"Move the Chrome window to the {destination} then save", visual=True)
                self.check_result(result, "changed")
                self.assertEqual(self.effects(), [])
        self.planner.next.assert_not_called()
        self.grab.assert_not_called()

    def test_failed_display_move_stops_chain_without_fallback_or_replay(self):
        for destination, layout in (("other monitor", "other_display"), ("screen below", "below_display")):
            with self.subTest(destination=destination):
                self.desktop.reset_mock()
                self.desktop.arrange.side_effect = [None, RuntimeError("private display details")]
                result = self.dispatch(f"Center Chrome then move it to the {destination} then save", visual=True)
                self.check_result(result, "changed", actions=1)
                self.assertEqual(self.effects(), [call.arrange("center", expected="chrome"),
                                                  call.arrange(layout, expected="chrome")])
                self.assertNotIn("private display details", result.text)
        self.planner.next.assert_not_called()
        self.grab.assert_not_called()

    def test_window_grammar_requires_an_explicit_subject_and_layout(self):
        for phrase, layout in (("put it on the right", "right"), ("center this window", "center"),
                               ("maximise the window", "maximize"), ("restore it", "restore"),
                               ("move it to the previous monitor", "previous_display"),
                               ("move this window to the primary display", "main_display")):
            with self.subTest(phrase=phrase):
                self.assertEqual(local_plan(phrase), (Action("window", layout),))
                self.assertEqual(decode_action(reply("window", layout), False), Action("window", layout))
        for bad in ("move left", "move the caret to the left", "do not restore it",
                    "move the window to the next page", "move Chrome to the left after quitting"):
            self.assertIsNone(local_plan(bad))
        for bad in ("left screen", "monitor:1", "/bin/app", "LEFT"):
            with self.assertRaises(ValueError):
                decode_action(reply("window", bad), True)

    def test_layout_checks_focus_guide_wayland_and_unconfirmed_geometry(self):
        self.check_result(self.dispatch("center Firefox"), "changed")
        guide = self.dispatch("move the window to the next monitor", guide=True)
        self.check_result(guide, "guide")
        self.assertIn("next display", guide.text)
        self.desktop.launch_only.return_value = True
        self.check_result(self.dispatch("center the window"), "changed")
        self.assertFalse(self.effects())
        self.desktop.launch_only.return_value = False
        self.desktop.arrange.side_effect = RuntimeError("private geometry")
        failure = self.dispatch("center the window")
        self.check_result(failure, "changed")
        self.assertNotIn("private", failure.text)

    def test_planner_setup_failure_happens_before_capture_or_portal(self):
        for portal in (True, False):
            self.desktop.launch_only.return_value = portal
            planner = Mock(spec_set=["prepare", "next"])
            planner.prepare.side_effect = engine.PlannerSetupError("Check Codex sign-in.")
            with patch.object(engine, "portal_frame") as portal_frame:
                result = self.dispatch(visual=True, guide=portal, planner=planner)
                self.check_result(result, "failed")
                self.assertIn("Codex", result.text)
                portal_frame.assert_not_called()
                planner.next.assert_not_called()
                self.grab.assert_not_called()
                self.check_result(self.dispatch("draw a star", planner=planner), "sent", actions=1)
                planner.prepare.assert_called_once()

    def test_swapping_windows_while_codex_starts_does_not_grab_the_replacement(self):
        planner = Mock(spec_set=["prepare", "next"])
        planner.prepare.side_effect = lambda cancel: setattr(self.desktop.identity, "return_value", (55, 77))
        self.check_result(self.dispatch(visual=True, planner=planner), "changed")
        planner.next.assert_not_called()
        self.grab.assert_not_called()

    def test_text_setup_preserves_the_requested_editor(self):
        self.desktop.active.return_value = "editor"
        planner = Mock(spec_set=["prepare", "next"])
        planner.prepare.side_effect = lambda cancel: setattr(self.desktop.identity, "return_value", (11, 55))
        planner.next.side_effect = [reply("type", "sample"), DONE]
        self.check_result(self.dispatch(planner=planner), "changed")
        planner.next.assert_not_called()
        self.assertFalse(self.effects())

    def test_unconfirmed_new_window_never_edits_the_original(self):
        self.desktop.active.return_value = "editor"
        self.desktop.identity.return_value = ("editor", 25, 8)
        self.desktop.window_inventory.return_value = frozenset({25})
        def change_child(*args, **kw):
            self.desktop.identity.return_value = ("editor", 25, 9)
        self.desktop.shortcut.side_effect = change_child
        self.planner.next.side_effect = [reply("key", "new_window"), reply("type", "sample"), DONE]
        self.check_result(self.dispatch(), "changed", actions=1, calls=1)
        self.desktop.type_text.assert_not_called()
        self.check_result(self.dispatch("Open a new window then press backspace"), "changed", actions=1)
        self.assertEqual(self.desktop.shortcut.call_args_list, [call("new_window", expected="editor")] * 2)

    def test_scroll_can_change_the_focused_child(self):
        self.desktop.identity.return_value = ("chrome", 25, 8)
        def change_child(*args, **kw):
            self.desktop.identity.return_value = ("chrome", 25, 9)
        self.desktop.scroll.side_effect = change_child
        self.grab.side_effect = [page_frame(0), page_frame(17)]
        self.planner.next.side_effect = [reply("scroll", "4"), DONE]
        self.check_result(self.dispatch(visual=True), "answer", actions=1, calls=2, captures=2)

    def test_same_app_other_window_stops_before_another_capture(self):
        def switch(*args, **kw):
            self.desktop.identity.return_value = (44, 15)
        self.desktop.shortcut.side_effect = switch
        self.planner.next.side_effect = [reply("key", "find"), DONE]
        self.check_result(self.dispatch(visual=True), "changed", actions=1, calls=1, captures=1)
        self.grab.assert_called_once()

    def test_new_window_requested_may_acquire_its_own_identity(self):
        self.desktop.window_inventory.side_effect = [frozenset({11}), frozenset({11, 44})]
        def switch(*args, **kw):
            self.desktop.identity.return_value = (44, 15)
        self.desktop.shortcut.side_effect = switch
        self.planner.next.side_effect = [reply("key", "new_window"), DONE]
        self.check_result(self.dispatch(visual=True), "answer", actions=1, calls=2, captures=2)

    def test_focus_within_the_same_window_can_change_between_steps(self):
        self.desktop.identity.return_value = ("chrome", 42, 123)
        def focus_child(*args, **kw):
            self.desktop.identity.return_value = ("chrome", 42, 456)
        self.desktop.shortcut.side_effect = focus_child
        self.planner.next.side_effect = [reply("key", "find"), DONE]
        self.check_result(self.dispatch(visual=True), "answer", actions=1, calls=2, captures=2)

    def test_resizing_cannot_confirm_scroll_even_if_the_pixels_appear_to_move(self):
        self.planner.next.side_effect = [reply("scroll", "4"), DONE]
        self.grab.side_effect = [page_frame(0), page_frame(17)]
        self.desktop.scroll.side_effect = lambda *args, **kw: setattr(
            self.desktop.bounds, "return_value", (-240, 50, 201, 121))
        self.check_result(self.dispatch(visual=True), "changed", actions=1, calls=1, captures=2)
        self.desktop.scroll.assert_called_once()

    def test_opposite_and_unrelated_motion_cannot_confirm_scroll(self):
        for frame in (page_frame(-17), page_frame(0, 23), b"no usable frame"):
            with self.subTest(size=len(frame)):
                self.desktop.scroll.reset_mock()
                self.planner.next.side_effect = [reply("scroll", "4"), DONE]
                self.grab.side_effect = [page_frame(0), frame, frame]
                self.check_result(self.dispatch(visual=True), "changed", actions=1, calls=1, captures=3)
                self.desktop.scroll.assert_called_once()

    def test_unchanged_visual_scroll_does_not_resubmit(self):
        self.planner.next.side_effect = [reply("scroll", "-4"), DONE]
        result = self.dispatch(visual=True)
        self.check_result(result, "changed", actions=1, calls=1, captures=3)
        self.assertIn("scroll", result.text)
        self.desktop.scroll.assert_called_once()

    def test_delayed_repaint_is_rechecked_locally(self):
        self.planner.next.side_effect = [reply("scroll", "4"), DONE]
        self.grab.side_effect = [page_frame(0), page_frame(0), page_frame(17)]
        self.check_result(self.dispatch(visual=True), "answer", actions=1, calls=2, captures=3)
        self.assertEqual(self.planner.next.call_args.args[3], page_frame(17))

    def test_repeated_scroll_can_continue_when_content_advances(self):
        self.planner.next.side_effect = [reply("scroll", "4"), reply("scroll", "4"), DONE]
        self.grab.side_effect = [page_frame(0), page_frame(17), page_frame(35)]
        self.check_result(self.dispatch(visual=True), "answer", actions=2, calls=3, captures=3)

    def test_alternating_steps_on_static_content_stop_before_retyping(self):
        self.desktop.active.return_value = "editor"
        self.planner.next.side_effect = [reply("type", "a"), reply("key", "left"), reply("type", "a")]
        self.check_result(self.dispatch(visual=True), "unverified", actions=1, calls=2, captures=2)
        self.desktop.type_text.assert_called_once()
        self.desktop.shortcut.assert_not_called()

    def test_text_only_edit_does_not_repeat_or_undo_unconfirmed_typing(self):
        self.desktop.active.return_value = "editor"
        for key in ("left", "undo"):
            with self.subTest(key=key):
                self.desktop.reset_mock()
                self.planner.next.side_effect = [reply("type", "hello"), reply("key", key),
                                                 reply("type", "hello"), DONE]
                self.check_result(self.dispatch(), "unverified", actions=1, calls=2)
                self.desktop.type_text.assert_called_once()
                self.desktop.shortcut.assert_not_called()

    def test_visual_edit_can_continue_when_the_editor_updates(self):
        self.desktop.active.return_value = "editor"
        self.grab.side_effect = [b"empty", b"updated", b"caret"]
        self.planner.next.side_effect = [reply("type", "hello"), reply("key", "left"), DONE]
        self.check_result(self.dispatch(visual=True), "answer", actions=2, calls=3, captures=3)
        self.desktop.shortcut.assert_called_once_with("left", expected="editor")

    def test_same_image_cannot_confirm_a_click_even_after_a_blank_reply(self):
        for retry in ([], [engine.EmptyPlan("Blank")]):
            with self.subTest(retry=bool(retry)):
                self.desktop.reset_mock()
                self.planner.next.side_effect = [CLICK, *retry, DONE]
                count = 2 + len(retry)
                self.check_result(self.dispatch(visual=True), "unverified", actions=1, calls=count, captures=count)
                self.desktop.click.assert_called_once()

    def test_unverified_scroll_cannot_be_followed_by_an_unseen_shortcut(self):
        self.planner.next.side_effect = [reply("scroll", "-1"), reply("key", "left"), DONE]
        self.check_result(self.dispatch(), "unverified", actions=1, calls=2)
        self.desktop.shortcut.assert_not_called()

    def test_native_chain_bypasses_selected_visual_planner(self):
        result = self.dispatch("Open a new tab then scroll down and draw a star then press escape",
                               visual=True)
        self.check_result(result, "sent", actions=4)
        self.assertEqual(self.effects(), [call.shortcut("new_tab", expected="chrome"),
                                          call.scroll(-4, expected="chrome"),
                                          call.shortcut("escape", expected="chrome")])
        self.draw.assert_called_once_with("star")
        self.planner.next.assert_not_called()
        self.grab.assert_not_called()
        self.desktop.bounds.assert_not_called()
        self.status.assert_called_once_with("On this computer")

    def test_mixed_request_never_dispatches_the_recognized_prefix(self):
        text = "open a new tab then explain the chart"
        self.planner.next.side_effect = [reply("ask", "Which chart?")]
        result = self.dispatch(text)
        self.check_result(result, "ask", calls=1)
        self.assertEqual(result.text, "Which chart?")
        self.planner.next.assert_called_once_with(text, "chrome", (), None, engine.RequestBudget(self.stop, 180))
        self.assertEqual(self.effects(), [])

    def test_no_planner_stop_invalid_and_native_guide_do_no_desktop_work(self):
        for goal in ("Stop", "cancel", "stop everything", "Cloudy, cancel task!"):
            self.check_result(self.dispatch(goal, visual=True, guide=True), "stopped")
        for goal in (" ", "type x\0y", "x" * 4097):
            self.check_result(self.dispatch(goal, visual=True), "failed")
        self.check_result(self.dispatch(visual=True, planner=None), "ask")
        guide = self.dispatch("open Chrome and new tab in Chrome", guide=True, visual=True)
        self.check_result(guide, "guide")
        self.assertIn("Open chrome", guide.text)
        self.assertIn("Use new tab in chrome", guide.text)
        literal = self.dispatch("type private fixture", guide=True)
        self.assertNotIn("private fixture", literal.text)
        self.assertEqual(self.desktop.method_calls, [])
        self.grab.assert_not_called()
        self.planner.next.assert_not_called()

    def test_counted_navigation_has_no_model_calls_or_pixels_in_act_or_guide(self):
        goal = "Press Tab twice then Enter"
        preview = self.dispatch(goal, visual=True, guide=True)
        self.check_result(preview, "guide")
        self.assertEqual(preview.text, "Use tab → Use tab → Use enter")
        self.assertFalse(self.desktop.method_calls)
        self.check_result(self.dispatch(goal, visual=True), "sent", actions=3)
        self.assertEqual(self.effects(), [call.shortcut(k, expected="chrome") for k in ("tab", "tab", "enter")])
        self.grab.assert_not_called()
        self.planner.next.assert_not_called()

    def test_counted_navigation_stops_before_the_next_key_when_cancelled_or_redirected(self):
        def switch(*args, **kw):
            self.desktop.identity.return_value = (22, 12)
        self.desktop.shortcut.side_effect = switch
        self.check_result(self.dispatch("Press Tab twice then Enter"), "changed", actions=1)
        self.desktop.shortcut.assert_called_once_with("tab", expected="chrome")
        self.desktop.shortcut.reset_mock()
        self.desktop.shortcut.side_effect = lambda *a, **k: self.stop.set()
        self.check_result(self.dispatch("Press left three times"), "stopped", actions=1)
        self.desktop.shortcut.assert_called_once_with("left", expected="chrome")

    def test_native_typing_preserves_literals_and_never_targets_a_browser(self):
        literal = "  Undo and then Stop!  "
        for app in ("notes", "editor", "chrome", "terminal", ""):
            with self.subTest(app=app):
                self.desktop.reset_mock()
                self.desktop.active.return_value = app
                result = self.dispatch("type " + literal)
                if app in ("notes", "editor"):
                    self.check_result(result, "sent", actions=1)
                    self.desktop.type_text.assert_called_once_with(literal, expected=app)
                else:
                    self.check_result(result, "changed")
                    self.assertEqual(self.effects(), [])
                self.assertNotIn(literal, result.text)

    def test_draw_is_local_and_missing_callback_is_a_sanitized_failure(self):
        self.check_result(self.dispatch("clear annotations"), "sent", actions=1)
        self.draw.assert_called_once_with("clear")
        self.check_result(self.dispatch("draw an arrow", draw=None), "failed")
        self.assertEqual(self.desktop.method_calls, [])

    def test_leading_draw_cannot_redirect_input_during_paint_or_settling(self):
        for goal, when, before, app, after, drawn in (
                ("Circle my cursor then press Tab twice then Enter", "draw",
                 (11, 12, 13), "notes", (21, 22, 23), 1),
                ("Draw a star then press Enter", "wait",
                 ("editor", 11, 13), "editor", ("editor", 21, 23), 1),
                ("Draw a star then press Enter", "draw",
                 (11, 12, 13), "editor", (21, 12, 23), 1),
                ("Draw a star then clear drawings then scroll down", "wait",
                 ("editor", 11, 13), "editor", ("editor", 11, 23), 2)):
            with self.subTest(goal=goal, when=when, after=after):
                self.desktop.reset_mock()
                self.desktop.active.return_value = "editor"
                self.desktop.identity.return_value = before

                def switch(*args):
                    self.desktop.active.return_value = app
                    self.desktop.identity.return_value = after

                self.draw.side_effect = switch if when == "draw" else None
                self.stop.on_wait = switch if when == "wait" else None
                self.check_result(self.dispatch(goal), "changed", actions=drawn)
                self.assertEqual(self.effects(), [])

    def test_leading_draw_allows_tab_to_move_focus_after_dispatch(self):
        self.desktop.identity.return_value = ("chrome", 11, 1)

        def move_focus(*args, **kwargs):
            self.desktop.identity.return_value = ("chrome", 11, self.desktop.shortcut.call_count + 1)

        self.desktop.shortcut.side_effect = move_focus
        self.check_result(self.dispatch("Circle my cursor then press Tab twice then Enter"), "sent", actions=4)
        self.assertEqual(self.effects(), [call.shortcut(k, expected="chrome") for k in ("tab", "tab", "enter")])

    def test_leading_draw_cannot_adopt_a_window_when_the_original_is_unverified(self):
        self.desktop.identity.return_value = None
        self.draw.side_effect = lambda shape: setattr(self.desktop.identity, "return_value", (21, 22))
        self.check_result(self.dispatch("Draw a star then press Enter"), "changed")
        self.draw.assert_not_called()
        self.desktop.shortcut.assert_not_called()

    def test_draw_only_and_draw_before_launch_need_no_initial_window(self):
        self.desktop.active.return_value = ""
        self.desktop.identity.return_value = None
        self.check_result(self.dispatch("Draw a star then clear drawings"), "sent", actions=2)
        self.assertEqual(self.desktop.method_calls, [])

        def launch(app):
            self.desktop.active.assert_not_called()
            self.desktop.identity.assert_not_called()
            self.desktop.active.return_value = app
            self.desktop.identity.return_value = (21, 22, 23)

        self.desktop.launch.side_effect = launch
        self.check_result(self.dispatch("Draw a star then open Firefox then reload"), "sent", actions=3)
        self.assertEqual(self.effects(), [call.launch("firefox"), call.shortcut("reload", expected="firefox")])

    def test_draw_before_new_tab_pins_an_existing_browser_but_allows_a_launch(self):
        goal = "Draw a star then open a new tab in Chrome"
        self.draw.side_effect = lambda shape: setattr(self.desktop.identity, "return_value", (21, 22))
        self.check_result(self.dispatch(goal), "changed", actions=1)
        self.assertEqual(self.effects(), [])

        self.desktop.active.return_value = ""
        self.desktop.identity.return_value = None
        self.draw.side_effect = None

        def launch(app):
            self.desktop.active.return_value = app
            self.desktop.identity.return_value = (31, 32)

        self.desktop.launch.side_effect = launch
        self.check_result(self.dispatch(goal), "sent", actions=2)
        self.assertEqual(self.effects(), [call.launch("chrome"), call.shortcut("new_tab", expected="chrome")])

    def test_draw_cannot_redirect_a_planned_browser_launch_to_an_unrelated_window(self):
        def switch(shape):
            self.desktop.active.return_value = "firefox"
            self.desktop.identity.return_value = (21, 22)

        self.draw.side_effect = switch
        for app in ("editor", ""):
            with self.subTest(app=app):
                self.desktop.active.return_value = app
                self.check_result(self.dispatch("Draw a star then new tab then press Enter"), "changed", actions=1)
                self.assertEqual(self.effects(), [])

    def test_new_tab_waits_for_the_named_or_default_browser(self):
        for goal, launch, focused in (("Open a new tab in Chrome", "chrome", "chrome"),
                                      ("Open a new tab", "browser", "edge"),
                                      ("In Firefox, new tab", "firefox", "firefox")):
            with self.subTest(goal=goal):
                self.desktop.reset_mock()
                self.desktop.active.return_value = "chess"
                self.stop.on_wait = lambda: setattr(self.desktop.active, "return_value", focused)
                self.check_result(self.dispatch(goal), "sent", actions=1)
                self.assertEqual(self.effects(), [call.launch(launch),
                                                  call.shortcut("new_tab", expected=focused)])

    def test_launch_needs_focus_and_never_retries_the_launch(self):
        self.desktop.active.return_value = "edge"
        self.check_result(self.dispatch("launch Chrome then open a tab"), "changed")
        self.assertEqual(self.effects(), [call.launch("chrome")])
        self.assertGreaterEqual(self.stop.now, 4)

    def test_relative_commands_never_launch_or_redirect(self):
        for app, text in (("editor", "close tab"), ("chrome", "next tab in Firefox"),
                          ("files", "focus the address bar"), ("", "paste"), ("terminal", "save")):
            self.desktop.active.return_value = app
            with self.subTest(text=text):
                self.check_result(self.dispatch(text), "changed")
                self.assertEqual(self.effects(), [])

    def test_focus_change_between_native_actions_preserves_partial_count(self):
        self.stop.on_wait = lambda: setattr(self.desktop.active, "return_value", "firefox")
        self.check_result(self.dispatch("new tab then next tab"), "changed", actions=1)
        self.assertEqual(self.effects(), [call.shortcut("new_tab", expected="chrome")])

    def test_alt_tab_to_same_app_after_move_blocks_follow_up(self):
        for app, command, replacement in (
                ("notes", "save", (21, 12)), ("chrome", "close tab", (21, 12)),
                ("notes", "undo", (11, 22)), ("chrome", "scroll down", (21, 12))):
            with self.subTest(app=app, command=command):
                self.desktop.reset_mock()
                self.desktop.active.return_value = app
                self.desktop.identity.return_value = (11, 12)
                self.stop.on_wait = lambda: setattr(self.desktop.identity, "return_value", replacement)
                self.check_result(self.dispatch("move it to the next display then " + command),
                                  "changed", actions=1)
                self.assertEqual(self.effects(), [call.arrange("next_display", expected=app)])

    def test_explicit_and_implicit_launch_retarget_then_allow_child_focus(self):
        def launch(app):
            self.desktop.active.return_value = app
            self.desktop.identity.return_value = (23, 24, 35)

        def change_child(*args, **kwargs):
            self.desktop.identity.return_value = (23, 24, 36)

        self.desktop.launch.side_effect = launch
        self.desktop.shortcut.side_effect = change_child
        for clause in ("open Firefox then new tab", "new tab in Firefox"):
            with self.subTest(clause=clause):
                self.desktop.reset_mock()
                self.desktop.active.return_value = "chrome"
                self.desktop.identity.return_value = (11, 12, 13)
                result = self.dispatch("center this window then " + clause + " then reload")
                self.check_result(result, "sent", actions=4 if clause.startswith("open") else 3)
                self.assertEqual(self.effects(), [call.arrange("center", expected="chrome"),
                                                  call.launch("firefox"),
                                                  call.shortcut("new_tab", expected="firefox"),
                                                  call.shortcut("reload", expected="firefox")])

    def test_launch_pins_before_settling_for_native_and_planned_requests(self):
        self.stop.on_wait = lambda: setattr(self.desktop.identity, "return_value", (99, 12))
        for goal in ("open Chrome then new tab", GOAL):
            with self.subTest(goal=goal):
                self.desktop.reset_mock()
                self.desktop.identity.return_value = (11, 12)
                self.planner.next.side_effect = [reply("launch", "chrome"), DONE]
                self.check_result(self.dispatch(goal, visual=True), "changed", actions=1,
                                  calls=int(goal == GOAL), captures=int(goal == GOAL))
                self.assertEqual(self.effects(), [call.launch("chrome")])

    def test_new_window_confirmation_cannot_be_reused_after_switch_back(self):
        old, new = (11, 12, 13), (21, 12, 23)
        for after in (old, (31, 12, 33), (21, 12, 24)):
            with self.subTest(after=after):
                self.desktop.reset_mock()
                self.desktop.identity.return_value = old
                self.desktop.window_inventory.side_effect = [frozenset({11}), frozenset({11, 21})]

                def open_window(*args, **kwargs):
                    self.desktop.identity.return_value = new

                self.desktop.shortcut.side_effect = open_window
                # The user returns to A, selects C, or focuses another child of B.
                self.stop.on_wait = lambda: setattr(self.desktop.identity, "return_value", after)
                result = self.dispatch("new window then move it to the next screen")
                self.desktop.shortcut.assert_called_once_with("new_window", expected="chrome")
                if after[:2] != new[:2]:
                    self.check_result(result, "changed", actions=1)
                    self.desktop.arrange.assert_not_called()
                else:
                    self.check_result(result, "sent", actions=2)
                    self.desktop.arrange.assert_called_once_with("next_display", expected="chrome")

    def test_existing_same_app_window_cannot_satisfy_a_new_window_request(self):
        for before, other in [((11, 7, 1), (22, 7, 2)), ((11, 7), (22, 9)),
                              (("editor", 11, 1), ("editor", 22, 2))]:
            for goal in ("new window", "new window then press backspace", GOAL):
                with self.subTest(before=before, other=other, goal=goal):
                    self.desktop.reset_mock()
                    self.grab.reset_mock()
                    self.desktop.active.return_value = "editor"
                    self.desktop.identity.return_value = before
                    self.desktop.window_inventory.return_value = frozenset({11, 22})
                    self.desktop.shortcut.side_effect = lambda *a, **k: setattr(
                        self.desktop.identity, "return_value", other)
                    self.planner.next.side_effect = [reply("key", "new_window"), reply("type", "sample"), DONE]
                    result = self.dispatch(goal, visual=goal == GOAL)
                    calls = int(goal == GOAL)
                    self.check_result(result, "changed", actions=1, calls=calls, captures=calls)
                    self.assertEqual(self.effects(), [call.shortcut("new_window", expected="editor")])
                    self.assertEqual(self.grab.call_count, calls)

    def test_new_window_requires_a_complete_inventory_and_stable_source_before_posting(self):
        for rows in (frozenset(), frozenset({22}), RuntimeError("private"), None):
            with self.subTest(rows=rows):
                self.desktop.window_inventory.side_effect = [rows]
                result = self.dispatch("new window then press backspace")
                self.check_result(result, "changed")
                self.assertNotIn("private", result.text)
        def switch():
            self.desktop.identity.return_value = (22, 12)
            return frozenset({11, 22})
        self.desktop.window_inventory.side_effect = switch
        self.check_result(self.dispatch("new window"), "changed")
        self.desktop.shortcut.assert_not_called()

    def test_missing_destination_in_post_inventory_cannot_authorize_input(self):
        self.desktop.shortcut.side_effect = lambda *a, **k: setattr(self.desktop.identity, "return_value", (22, 12))
        self.check_result(self.dispatch("new window then press backspace"), "changed", actions=1)
        self.desktop.shortcut.assert_called_once_with("new_window", expected="chrome")

    def test_switch_during_destination_inventory_invalidates_standalone_proof(self):
        def inventory():
            if self.desktop.shortcut.called:
                self.desktop.identity.return_value = (11, 12)
                return frozenset({11, 22})
            return frozenset({11})
        self.desktop.window_inventory.side_effect = inventory
        self.desktop.shortcut.side_effect = lambda *a, **k: setattr(self.desktop.identity, "return_value", (22, 12))
        self.check_result(self.dispatch("new window"), "changed", actions=1)
        self.desktop.shortcut.assert_called_once_with("new_window", expected="chrome")

    def test_stop_during_new_window_inventory_never_posts(self):
        def cancel():
            self.stop.set()
            return frozenset({11})
        self.desktop.window_inventory.side_effect = cancel
        self.check_result(self.dispatch("new window"), "stopped")
        self.desktop.shortcut.assert_not_called()

    def test_standalone_new_window_requires_a_different_top_level(self):
        self.desktop.identity.return_value = ("chrome", 42, 1)
        self.desktop.window_inventory.return_value = frozenset({42})
        self.stop.on_wait = lambda: setattr(self.desktop.identity, "return_value", ("chrome", 42, 2))
        self.check_result(self.dispatch("open a new window"), "changed", actions=1)
        self.assertEqual(self.effects(), [call.shortcut("new_window", expected="chrome")])

    def test_standalone_new_window_waits_for_proof_without_reposting(self):
        self.desktop.window_inventory.side_effect = [frozenset({11}), frozenset({11, 21})]
        self.stop.on_wait = lambda: setattr(self.desktop.identity, "return_value", (21, 12))
        self.check_result(self.dispatch("new window"), "sent", actions=1)
        self.assertGreater(self.stop.now, 0)
        self.assertEqual(self.effects(), [call.shortcut("new_window", expected="chrome")])

    def test_standalone_new_window_without_initial_identity_never_posts(self):
        self.desktop.identity.return_value = None
        self.check_result(self.dispatch("new window"), "changed")
        self.assertFalse(self.effects())

    def test_new_window_may_arrive_after_the_shortcut_returns(self):
        self.desktop.window_inventory.side_effect = [frozenset({11}), frozenset({11, 21})]
        self.stop.on_wait = lambda: setattr(self.desktop.identity, "return_value", (21, 12))
        self.check_result(self.dispatch("new window then reload"), "sent", actions=2)
        self.assertEqual(self.effects(), [call.shortcut("new_window", expected="chrome"),
                                          call.shortcut("reload", expected="chrome")])

    def test_x11_child_can_change_but_another_top_level_cannot(self):
        self.desktop.identity.side_effect = [("chrome", 42, 3), ("chrome", 42, 4), ("chrome", 43, 5)]
        self.check_result(self.dispatch("new tab then reload then close tab"), "changed", actions=2)
        self.assertEqual(self.effects(), [call.shortcut("new_tab", expected="chrome"),
                                          call.shortcut("reload", expected="chrome")])

    def test_lost_identity_does_not_fall_back_to_app_name(self):
        for missing in (RuntimeError("private fixture"), None, (), (11,)):
            with self.subTest(missing=missing):
                self.desktop.reset_mock()
                self.desktop.identity.side_effect = [(11, 12), missing]
                result = self.dispatch("scroll down then reload")
                self.check_result(result, "changed", actions=1)
                self.assertNotIn("private fixture", result.text)
                self.desktop.shortcut.assert_not_called()

    def test_cancel_or_deadline_during_identity_check_prevents_dispatch(self):
        def interrupted():
            if timeout:
                self.stop.now += 1
            else:
                self.stop.set()
            return (99, 12)

        for timeout in (True, False):
            with self.subTest(timeout=timeout):
                self.desktop.reset_mock()
                self.desktop.identity.side_effect = None
                self.stop.on_wait = lambda: setattr(self.desktop.identity, "side_effect", interrupted)
                result = self.dispatch("undo then save", seconds=1)
                self.check_result(result, "timeout" if timeout else "stopped", actions=1)
                self.desktop.shortcut.assert_called_once_with("undo", expected="chrome")

    def test_concurrent_request_cannot_rebind_suspended_request(self):
        waiting, resume = threading.Event(), threading.Event()

        def settle():
            waiting.set()
            self.assertTrue(resume.wait(3))

        self.stop.on_wait = settle
        runner = engine.Engine(self.desktop)
        with ThreadPoolExecutor(max_workers=1) as worker:
            first = worker.submit(runner.run, "move it to the right then close tab", self.stop)
            try:
                self.assertTrue(waiting.wait(3))
                self.desktop.identity.return_value = (21, 12)
                self.check_result(runner.run("new tab then reload", VirtualStop()), "sent", actions=2)
            finally:
                resume.set()
            self.check_result(first.result(timeout=3), "changed", actions=1)
        self.assertEqual(self.effects(), [call.arrange("right", expected="chrome"),
                                          call.shortcut("new_tab", expected="chrome"),
                                          call.shortcut("reload", expected="chrome")])

    def test_local_and_planner_limits_stop_before_the_next_effect(self):
        for args in ({"max_steps": 0}, {"max_steps": 101}, {"seconds": 0}, {"seconds": 601}):
            with self.subTest(args=args), self.assertRaises(ValueError):
                engine.Engine(self.desktop, **args)
        self.check_result(self.dispatch("undo then redo", max_steps=1), "limit", actions=1)
        self.planner.next.side_effect = [reply("scroll", "1")]
        self.check_result(self.dispatch(max_steps=1), "limit", actions=1, calls=1)
        self.assertEqual(self.effects(), [call.shortcut("undo", expected="chrome"),
                                          call.scroll(1, expected="chrome")])

    def test_text_planning_sends_only_descriptions_and_no_pixels(self):
        self.desktop.active.return_value = "editor"
        literal = "Private fixture Ω"
        self.planner.next.side_effect = [reply("key", "left"), reply("type", literal), DONE]
        result = self.dispatch()
        self.check_result(result, "unverified", actions=2, calls=3)
        self.assertEqual(self.effects(), [call.shortcut("left", expected="editor"),
                                          call.type_text(literal, expected="editor")])
        typed = "Type the requested text in the editor"
        self.assertEqual(self.planner.next.call_args_list, [
            call(GOAL, "editor", (), None, engine.RequestBudget(self.stop, 180)),
            call(GOAL, "editor", ("Use left",), None, engine.RequestBudget(self.stop, 180)),
            call(GOAL, "editor", ("Use left", typed), None, engine.RequestBudget(self.stop, 180))])
        self.grab.assert_not_called()
        self.desktop.bounds.assert_not_called()

    def test_text_planner_rejects_unseen_click_confirmation_and_wrong_editor(self):
        for raw, outcome in ((CLICK, "failed"), (reply("key", "enter"), "changed"),
                             (reply("type", "hello"), "changed"), (reply("key", "paste"), "failed")):
            with self.subTest(raw=raw):
                self.planner.next.side_effect = [raw]
                self.check_result(self.dispatch(), outcome, calls=1)
                self.assertEqual(self.effects(), [])
        self.grab.assert_not_called()

    def test_text_planning_requires_the_original_app_and_focused_child(self):
        for attr, changed in (("active", "firefox"), ("identity", (11, 13))):
            with self.subTest(attr=attr):
                def switch(*args):
                    getattr(self.desktop, attr).return_value = changed
                    return reply("key", "undo")

                self.desktop.active.return_value = "chrome"
                self.desktop.identity.return_value = (11, 12)
                self.planner.next.side_effect = switch
                self.check_result(self.dispatch(), "changed", calls=1)
                self.assertEqual(self.effects(), [])
        self.desktop.active.return_value = ""
        self.planner.next.side_effect = [reply("key", "undo")]
        self.check_result(self.dispatch(), "changed", calls=1)
        self.assertEqual(self.effects(), [])

    def test_planner_launch_waits_before_the_next_observation(self):
        self.desktop.active.return_value = ""
        self.stop.on_wait = lambda: setattr(self.desktop.active, "return_value", "firefox")
        self.planner.next.side_effect = [reply("launch", "firefox"), reply("draw", "circle"), DONE]
        self.check_result(self.dispatch(), "answer", actions=2, calls=3)
        self.assertEqual(self.effects(), [call.launch("firefox")])
        self.draw.assert_called_once_with("circle")
        self.assertEqual([c.args[1] for c in self.planner.next.call_args_list], ["", "firefox", "firefox"])

    def test_repeated_decoded_step_is_not_replayed(self):
        self.planner.next.side_effect = [reply("scroll", "-1"), '{"value":"-1","action":"scroll"}']
        self.check_result(self.dispatch(), "ask", actions=1, calls=2)
        self.desktop.scroll.assert_called_once_with(-1, expected="chrome")

    def test_visual_click_uses_current_frame_and_global_origin_once(self):
        self.grab.side_effect = [b"first", b"second"]
        self.planner.next.side_effect = [CLICK, DONE]
        result = self.dispatch(visual=True)
        self.check_result(result, "answer", actions=1, calls=2, captures=2)
        self.desktop.click.assert_called_once_with(-190, 125, expected="chrome")
        self.assertEqual(self.planner.next.call_args_list, [
            call(GOAL, "chrome", (), b"first", engine.RequestBudget(self.stop, 180)),
            call(GOAL, "chrome", ("Click at 25% from the left, 75% from the top",), b"second", engine.RequestBudget(self.stop, 180))])

    def test_empty_capture_never_authorizes_click_even_in_visual_mode(self):
        self.grab.return_value = b""
        self.planner.next.side_effect = [CLICK]
        result = self.dispatch(visual=True)
        self.assertEqual(result.outcome, "failed")
        self.assertEqual(result.actions, 0)
        self.assertEqual(self.effects(), [])

    def test_window_switch_while_pinning_stops_before_capture(self):
        self.desktop.identity.side_effect = [(11, 12), (11, 13)]
        self.check_result(self.dispatch(visual=True), "changed")
        self.grab.assert_not_called()
        self.planner.next.assert_not_called()

    def test_guide_question_needs_input_instead_of_reporting_a_step(self):
        question = "Which chart should I explain?"
        for portal in (False, True):
            for visual in (False, True):
                with self.subTest(portal=portal, visual=visual):
                    self.desktop.launch_only.return_value = portal
                    self.planner.next.side_effect = [reply("ask", question)]
                    with patch.object(engine, "portal_frame", return_value=b"portal frame"):
                        result = self.dispatch(guide=True, visual=visual)
                    self.check_result(result, "ask", calls=1, captures=int(visual))
                    self.assertEqual(result.text, question)
                    self.assertFalse(result.typing_started)
                    self.assertEqual(self.effects(), [])
                    self.draw.assert_not_called()

    def test_guide_does_not_record_a_planner_claim_as_a_completed_action(self):
        for portal in (False, True):
            self.desktop.launch_only.return_value = portal
            self.planner.next.side_effect = [reply("done", "The task is complete.")]
            result = self.dispatch(guide=True)
            self.check_result(result, "answer", calls=1)
            self.assertIn("No actions were sent", result.text)
            self.assertIn("Guide only", self.planner.next.call_args.args[0])
            self.assertIn(GOAL, self.planner.next.call_args.args[0])
            self.assertEqual(self.effects(), [])

    def test_format_retry_counts_as_a_call_and_not_as_an_extra_action(self):
        planner = Mock(spec_set=["next", "retry_count"])
        planner.retry_count = 4

        def propose(*args):
            if planner.next.call_count == 1:
                planner.retry_count += 1
                return reply("key", "new_tab")
            return DONE

        planner.next.side_effect = propose
        outcome = self.dispatch(planner=planner, max_steps=2)
        self.check_result(outcome, "answer", actions=1, calls=3)
        self.assertEqual(self.effects(), [call.shortcut("new_tab", expected="chrome")])

    def test_provider_failure_after_retry_includes_attempts_and_plain_language_reason(self):
        planner = Mock(spec_set=["next", "retry_count"])
        planner.retry_count = 0

        def fail(*args):
            planner.retry_count += 1
            raise engine.PlannerReplyError("Select an installed model.")

        planner.next.side_effect = fail
        result = self.dispatch(planner=planner)
        self.check_result(result, "failed", calls=2)
        self.assertEqual(result.text, "Select an installed model.")
        self.assertFalse(self.effects())

    def test_visual_guide_describes_one_action_without_clicking(self):
        self.planner.next.side_effect = [CLICK]
        guide = self.dispatch(visual=True, guide=True)
        self.check_result(guide, "guide", calls=1, captures=1)
        self.assertIn("25%", guide.text)
        self.assertIn("75%", guide.text)
        self.assertEqual(self.effects(), [])

    def test_portal_coordinates_never_turn_into_a_global_marker(self):
        self.desktop.launch_only.return_value = True
        self.planner.next.side_effect = [CLICK]
        guide_point = Mock()
        with patch.object(engine, "portal_frame", return_value=b"window"):
            result = self.dispatch(visual=True, guide=True, guide_point=guide_point)
        self.check_result(result, "guide", calls=1, captures=1)
        self.assertIn("25%", result.text)
        guide_point.assert_not_called()
        self.assertFalse(self.effects())

    def test_unsupported_focus_and_invalid_bounds_stop_before_capture(self):
        for unsupported in ("", "terminal", "other"):
            self.desktop.active.return_value = unsupported
            self.check_result(self.dispatch(visual=True), "changed")
        self.desktop.active.return_value = "chrome"
        for rect in ((), (0, 1, 2), (True, 0, 10, 20), (0, 0, 1, 1.5), (0, 0, 0, 50),
                     (0, 0, 1, -1), (0, 0, 16385, 1), (0, 0, 1, 16385), (0, 0, 8000, 5001)):
            with self.subTest(rect=rect):
                self.desktop.bounds.return_value = rect
                self.check_result(self.dispatch(visual=True), "changed")
        self.grab.assert_not_called()
        self.planner.next.assert_not_called()

    def test_focus_or_geometry_change_during_capture_discards_the_frame(self):
        for field, value in (("active", "notes"), ("identity", (11, 99)), ("bounds", (0, 0, 201, 101))):
            with self.subTest(field=field):
                def move(surface):
                    getattr(self.desktop, field).return_value = value
                    return b"do not send"

                method = getattr(self.desktop, field)
                original = method.return_value
                self.grab.side_effect = move
                self.check_result(self.dispatch(visual=True), "changed", captures=1)
                method.return_value = original
        self.planner.next.assert_not_called()
        self.assertEqual(self.effects(), [])

    def test_stale_visual_coordinates_are_never_used_after_inference(self):
        for field, value in (("active", "edge"), ("identity", (12, 12)), ("bounds", (-240, 50, 201, 102))):
            with self.subTest(field=field):
                def move(*args):
                    getattr(self.desktop, field).return_value = value
                    return CLICK

                method = getattr(self.desktop, field)
                original = method.return_value
                self.planner.next.side_effect = move
                self.check_result(self.dispatch(visual=True), "changed", calls=1, captures=1)
                method.return_value = original
        self.assertEqual(self.effects(), [])

    def test_change_after_a_step_prevents_sending_another_frame(self):
        self.planner.next.side_effect = [CLICK]
        self.stop.on_wait = lambda: setattr(self.desktop.active, "return_value", "notes")
        result = self.dispatch(visual=True)
        self.assertEqual((result.outcome, result.actions, result.calls), ("changed", 1, 1))
        self.planner.next.assert_called_once()
        self.desktop.click.assert_called_once()

    def test_cancellation_before_dispatch_bypasses_all_work(self):
        self.stop.set()
        for text in ("new tab", GOAL):
            self.check_result(self.dispatch(text, visual=True), "stopped")
        self.assertEqual(self.desktop.method_calls, [])
        self.status.assert_not_called()
        self.grab.assert_not_called()
        self.planner.next.assert_not_called()

    def test_cancellation_while_waiting_for_focus_or_settling(self):
        self.stop.on_wait = self.stop.set
        self.check_result(self.dispatch("open firefox and new tab"), "stopped")
        self.assertEqual(self.effects(), [call.launch("firefox")])
        self.stop.clear()
        self.check_result(self.dispatch("undo then redo"), "stopped", actions=1)
        self.desktop.shortcut.assert_called_once_with("undo", expected="chrome")

    def test_stop_during_capture_or_planning_prevents_the_next_side_effect(self):
        def grab(surface):
            self.stop.set()
            return b"discard"

        self.grab.side_effect = grab
        self.check_result(self.dispatch(visual=True), "stopped", captures=1)
        self.planner.next.assert_not_called()
        self.stop.clear()
        self.grab.side_effect = None

        def propose(goal, app, history, image, cancel):
            self.assertIs(cancel.event, self.stop)
            cancel.set()
            return CLICK

        self.planner.next.side_effect = propose
        self.check_result(self.dispatch(visual=True), "stopped", calls=1, captures=1)
        self.assertEqual(self.effects(), [])

    def test_deadline_during_provider_wait_discards_even_a_valid_action(self):
        def slow(*args):
            self.stop.now += 1
            return reply("key", "save")

        self.planner.next.side_effect = slow
        self.check_result(self.dispatch(seconds=1), "timeout", calls=1)
        self.assertEqual(self.effects(), [])

    def test_setup_and_planning_use_the_same_budget_without_user_cancellation(self):
        planner = Mock(spec_set=["next", "prepare"])
        planner.prepare.side_effect = lambda budget: budget.wait(.5)

        def slow(*args):
            budget = args[-1]
            self.assertIs(budget, planner.prepare.call_args.args[0])
            self.assertFalse(budget.is_set())
            self.assertTrue(budget.wait(30))
            raise RuntimeError("late")

        planner.next.side_effect = slow
        self.check_result(self.dispatch(seconds=1, planner=planner), "timeout", calls=1)
        self.assertEqual(self.stop.now, 1)
        self.assertFalse(self.stop.is_set())
        self.assertFalse(self.effects())

    def test_cancelling_before_the_portal_does_not_show_a_picker(self):
        self.desktop.launch_only.return_value = True
        self.status.side_effect = lambda _: self.stop.set()
        with patch.object(engine, "portal_frame") as chooser:
            self.check_result(self.dispatch(visual=True, guide=True), "stopped")
            chooser.assert_not_called()
        self.planner.next.assert_not_called()

    def test_unavailable_portal_explains_what_went_wrong_without_disclosing_errors(self):
        self.desktop.launch_only.return_value = True
        for code, hint in (("portal-cancelled-or-denied", "cancelled"), ("single-window-required", "one window"),
                           ("portal-timeout", "timed out"), ("portal-frame-unavailable", "frame"),
                           ("portal-stream-unavailable", "PipeWire"), ("private fixture data", "could not read")):
            with patch.object(engine, "portal_frame", side_effect=RuntimeError(code)):
                failure = self.dispatch(visual=True, guide=True)
                self.check_result(failure, "failed")
                self.assertIn(hint, failure.text)
                self.assertNotIn("private fixture", failure.text)
        self.planner.next.assert_not_called()

    def test_adapter_error_never_replays_or_exposes_exception_text(self):
        self.desktop.shortcut.side_effect = [None, OSError("private fixture")]
        result = self.dispatch("undo then save then redo")
        self.check_result(result, "failed", actions=1)
        self.assertNotIn("private fixture", result.text)
        self.assertEqual(self.effects(), [call.shortcut("undo", expected="chrome"),
                                          call.shortcut("save", expected="chrome")])

    def test_capture_and_provider_errors_are_sanitized_and_counted(self):
        self.grab.side_effect = ImportError("private fixture")
        failed = self.dispatch(visual=True)
        self.check_result(failed, "failed")
        self.assertNotIn("private fixture", failed.text)
        self.assertIn("dependency", failed.text)
        self.planner.next.assert_not_called()
        for error in (RuntimeError, TimeoutError, ValueError, OSError):
            with self.subTest(error=error):
                self.planner.next.side_effect = error("private fixture")
                result = self.dispatch()
                self.check_result(result, "failed", calls=1)
                self.assertNotIn("private fixture", result.text)
        self.assertEqual(self.effects(), [])


class CaptureTests(unittest.TestCase):
    def test_window_endpoints_do_not_cross_the_last_pixel(self):
        for rect, first, last in (((-100, -50, 201, 101), (-100, -50), (100, 50)),
                                  ((10, 20, 1, 1), (10, 20), (10, 20))):
            surface = engine.Surface("chrome", (1,), rect)
            self.assertEqual(surface.point(Action("click", x=0, y=0)), first)
            self.assertEqual(surface.point(Action("click", x=1000, y=1000)), last)

    def test_capture_requests_only_the_window_and_encodes_in_memory(self):
        surface = engine.Surface("notes", (3,), (-20, 10, 100, 70))
        for platform, flags in (("win32", {"all_screens": True}), ("linux", {"xdisplay": ""})):
            grabber = Mock()
            frame = grabber.grab.return_value
            frame.size = (100, 70)
            frame.convert.return_value.save.side_effect = lambda stream, *a, **kw: stream.write(b"jpeg")
            with self.subTest(platform=platform), patch.object(sys, "platform", platform), \
                    patch.dict(sys.modules, {"PIL": SimpleNamespace(ImageGrab=grabber)}):
                self.assertEqual(engine.capture(surface), b"jpeg")
                grabber.grab.assert_called_once_with(bbox=(-20, 10, 80, 80), **flags)
                frame.thumbnail.assert_called_once_with((1024, 1024))
                frame.convert.assert_called_once_with("RGB")
                save = frame.convert.return_value.save.call_args
                self.assertEqual((save.args[1:], save.kwargs), (("JPEG",), {"quality": 82}))
                frame.close.assert_called_once()

    def test_mismatched_size_and_encode_failure_both_release_the_frame(self):
        surface = engine.Surface("notes", (3,), (0, 0, 100, 70))
        for size, error in (((99, 70), engine.Changed), ((100, 70), OSError)):
            grabber = Mock()
            frame = grabber.grab.return_value
            frame.size = size
            frame.convert.return_value.save.side_effect = OSError("encode")
            with self.subTest(size=size), patch.dict(sys.modules, {"PIL": SimpleNamespace(ImageGrab=grabber)}):
                with self.assertRaises(error):
                    engine.capture(surface)
                frame.close.assert_called_once()
                if error is engine.Changed:
                    frame.convert.assert_not_called()
