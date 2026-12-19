"""Synthetic accessibility objects only. No desktop, native module or session bus."""

import importlib.util
import os
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


_path = Path(__file__).resolve().parents[1] / "cloudy_portable" / "linux_background.py"
_spec = importlib.util.spec_from_file_location("_background_test", _path)
bg = importlib.util.module_from_spec(_spec)
with patch.dict(sys.modules, {"pyatspi": None}):
    _spec.loader.exec_module(bg)


class Node:
    def __init__(self, role, *children, name="", states=(), value=""):
        self.role, self.children, self.name = role, list(children), name
        self.flags = {"VISIBLE", "SHOWING", "SENSITIVE", "ENABLED", *states}
        self.value, self.selection = value, 0
        self.inserts = []
        self.reads = 0
        self.result = True
        self.on_insert = self.on_editable = None

    childCount = property(lambda self: len(self.children))
    characterCount = property(lambda self: len(self.value))

    def getChildAtIndex(self, n):
        return self.children[n]

    def getRole(self):
        return self.role

    def getState(self):
        return SimpleNamespace(contains=self.flags.__contains__)

    def queryText(self):
        return self

    def queryEditableText(self):
        if self.on_editable:
            self.on_editable()
        return self

    def getNSelections(self):
        return self.selection

    def getText(self, start, end):
        self.reads += 1
        return self.value[start:end]

    def insertText(self, offset, text, length):
        self.inserts.append((offset, text, length))
        self.value = self.value[:offset] + text + self.value[offset:]
        if self.on_insert:
            self.on_insert()
        return self.result


def document(value="αβ"):
    return Node("TEXT", states=("EDITABLE", "MULTI_LINE"), value=value)


class BackgroundTests(unittest.TestCase):
    def setUp(self):
        self.doc = document()
        self.pane = Node("SCROLL_PANE", self.doc)
        self.frame = Node("FRAME", Node("PANEL", self.pane), name="Sample.txt")
        self.app = Node("APPLICATION", self.frame, name="gedit")
        self.front = Node("FRAME", states=("ACTIVE",))
        self.other = Node("APPLICATION", self.front, name="Other")
        self.desktop = Node("DESKTOP", self.app, self.other)
        self.api = SimpleNamespace(Registry=SimpleNamespace(getDesktop=lambda _: self.desktop))
        for prefix, names in (
            ("ROLE", "FRAME APPLICATION TEXT SCROLL_PANE PANEL TERMINAL PASSWORD_TEXT DIALOG ALERT FILE_CHOOSER"),
            ("STATE", "VISIBLE SHOWING ENABLED SENSITIVE ACTIVE FOCUSED EDITABLE MULTI_LINE "
                      "ICONIFIED PROTECTED MODAL DEFUNCT STALE BUSY SINGLE_LINE READ_ONLY"),
        ):
            for name in names.split():
                setattr(self.api, prefix + "_" + name, name)
        for item in (patch.object(sys, "platform", "linux"),
                     patch.object(bg.time, "sleep"), patch.object(bg, "_controller_active", return_value=False),
                     patch.dict(os.environ, {"XDG_SESSION_TYPE": "x11", "DISPLAY": ":0"}, clear=True),
                     patch.dict(sys.modules, {"pyatspi": self.api})):
            item.start()
            self.addCleanup(item.stop)

    def pick(self):
        (row,) = bg.targets()
        token, label = row
        self.assertEqual(label, "gedit — Sample.txt")
        self.assertNotIn("Sample.txt", repr(token))
        self.assertNotIn("αβ", repr(token))
        self.assertEqual(self.doc.inserts, [])
        return token

    def test_picker_waits_for_registration_but_append_does_not_retry(self):
        partial = Node("DESKTOP", self.other)
        registry = Mock(side_effect=[partial, partial, self.desktop, partial])
        self.api.Registry.getDesktop = registry
        with patch.object(bg.time, "sleep") as pause:
            token = self.pick()
            with self.assertRaisesRegex(RuntimeError, "background-changed"):
                bg.append(token, "never")
            self.assertEqual(registry.call_count, 4)
            self.assertEqual(pause.call_count, 2)
        self.assertEqual(self.doc.inserts, [])

    def test_late_duplicate_is_ambiguous_before_any_read(self):
        clone = Node("FRAME", Node("SCROLL_PANE", document()), name="sample.txt")
        self.desktop.children.append(Node("APPLICATION", clone, name="gedit"))
        registry = Mock(side_effect=[Node("DESKTOP", self.other), self.desktop])
        self.api.Registry.getDesktop = registry
        with patch.object(bg.time, "sleep") as pause, self.assertRaisesRegex(RuntimeError, "background-unavailable"):
            bg.targets()
        pause.assert_called_once()
        self.assertEqual(self.doc.reads, 0)

    def test_unusable_editor_does_not_hide_an_independent_document(self):
        doc = document("selected")
        doc.selection = 1
        frame = Node("FRAME", Node("SCROLL_PANE", doc), name="Other.txt")
        self.desktop.children.insert(0, Node("APPLICATION", frame, name="mousepad"))
        bg.append(self.pick(), "!")
        self.assertEqual(self.doc.value, "αβ!")
        self.assertEqual(doc.inserts, [])
        self.assertEqual(doc.reads, 0)

    def test_owner_mismatch_and_recycled_proxy_are_rejected(self):
        for node in (self.app, self.frame, self.doc):
            node.get_process_id = Mock(return_value=456)
        self.doc.get_process_id.return_value = 789
        self.assertEqual(bg.targets(), [])
        self.assertEqual(self.doc.reads, 0)
        self.doc.get_process_id.return_value = 456
        token = self.pick()
        for node in (self.app, self.frame, self.doc):
            node.get_process_id.return_value = 789
        with self.assertRaisesRegex(RuntimeError, "background-changed"):
            bg.append(token, "!")
        self.assertEqual(self.doc.inserts, [])

    def test_dialog_siblings_reject_document_even_after_last_read(self):
        for role in ("ALERT", "FILE_CHOOSER"):
            with patch.object(self.frame, "children", self.frame.children + [Node(role)]):
                self.assertEqual(bg.targets(), [])
        self.assertEqual(self.doc.reads, 0)
        token = self.pick()
        original = self.doc.getText

        def show_dialog(*args):
            value = original(*args)
            if self.doc.reads == 3:
                self.frame.children.append(Node("DIALOG"))
            return value

        self.doc.getText = show_dialog
        with self.assertRaisesRegex(RuntimeError, "background-changed"):
            bg.append(token, "x")
        self.assertEqual(self.doc.inserts, [])

    def test_absent_accessible_foreground_requires_controller_and_distinct_editor_pid(self):
        self.front.flags.remove("ACTIVE")
        with patch.object(bg, "_controller_active", return_value=True), patch.object(os, "getpid", return_value=99):
            self.assertEqual(bg.targets(), [])
            for node in (self.app, self.frame, self.doc):
                node.get_process_id = Mock(return_value=99)
            self.assertEqual(bg.targets(), [])
            for node in (self.app, self.frame, self.doc):
                node.get_process_id.return_value = 100
            token = self.pick()
            with patch.object(bg, "_controller_active", return_value=False), self.assertRaises(RuntimeError):
                bg.append(token, "lost focus")
            self.assertEqual(self.doc.inserts, [])
            bg.append(self.pick(), "!")
            self.assertEqual(self.doc.value, "αβ!")

    def test_delayed_readback_polls_without_inserting_twice(self):
        token = self.pick()

        def hide_result():
            self.doc.value = "αβ"

        self.doc.on_insert = hide_result
        with patch.object(bg.time, "sleep", side_effect=lambda _: setattr(self.doc, "value", "αβ!")) as pause:
            bg.append(token, "!")
        pause.assert_called_once()
        self.assertEqual(self.doc.inserts, [(2, "!", 1)])
        token = bg.targets()[0][0]
        self.doc.on_insert = lambda: setattr(self.doc, "value", "αβ!")
        with patch.object(bg.time, "sleep") as pause, self.assertRaisesRegex(RuntimeError, "unverified"):
            bg.append(token, "?")
        self.assertEqual(pause.call_count, 4)
        self.assertEqual(len(self.doc.inserts), 2)

    def test_picker_tokens_are_stable_and_only_the_chosen_editor_changes(self):
        doc = document("other")
        frame = Node("FRAME", Node("SCROLL_PANE", doc), name="Second.txt")
        self.desktop.children.append(Node("APPLICATION", frame, name="Mousepad"))
        first, second = bg.targets()
        self.desktop.children.reverse()
        self.assertEqual(bg.targets(), [second, first])
        bg.append(second[0], "!")
        self.assertEqual(doc.value, "other!")
        self.assertEqual(self.doc.inserts, [])

    def test_focus_change_during_final_text_read_blocks_insert(self):
        token = self.pick()
        read = self.doc.getText

        def focus_during_read(*args):
            value = read(*args)
            if self.doc.reads == 3:
                self.doc.flags.add("FOCUSED")
            return value

        self.doc.getText = focus_during_read
        with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
            bg.append(token, "x")
        self.assertEqual(self.doc.inserts, [])

    def test_exact_unicode_append_once_with_no_implicit_separator(self):
        token = self.pick()
        self.desktop.children.reverse()
        self.doc.on_insert = lambda: setattr(self.frame, "name", "*Sample.txt")
        text = "é\n\t😀 "
        self.assertIsNone(bg.append(token, text))
        self.assertEqual(self.doc.value, "αβ" + text)
        with self.assertRaises(RuntimeError):
            bg.append(token, text)
        self.assertEqual(self.doc.inserts, [(2, text, len(text.encode("utf-8")))])

    def test_exact_limits_and_empty_document(self):
        for size in (0, bg._MAX_DOCUMENT - bg._MAX_APPEND):
            self.doc.value = "a" * size
            token = bg.targets()[0][0]
            bg.append(token, "x" * bg._MAX_APPEND)
            self.assertEqual(self.doc.value, "a" * size + "x" * bg._MAX_APPEND)

    def test_invalid_token_text_and_result_size_never_write(self):
        token = self.pick()
        for text in (None, 4, "", "x" * 4097, "\x00", "\r", "\x1b", "\ud800", "\u202e"):
            with self.assertRaises(RuntimeError):
                bg.append(token, text)
        for bad in ("Sample.txt", 0, None, object(), bg._Token()):
            with self.assertRaises(RuntimeError):
                bg.append(bad, "x")
        self.doc.value = "a" * (bg._MAX_DOCUMENT - 1)
        with self.assertRaises(RuntimeError):
            bg.append(bg.targets()[0][0], "xx")
        self.assertEqual(self.doc.inserts, [])

    def test_unavailable_runtime_and_ambiguous_foreground(self):
        for env in ({"XDG_SESSION_TYPE": "wayland"}, {"WAYLAND_DISPLAY": "wayland-0"},
                    {"DISPLAY": "remote:1"}, {"XDG_SESSION_TYPE": ""}):
            with patch.dict(os.environ, env), self.assertRaises(RuntimeError):
                bg.targets()
        with patch.dict(sys.modules, {"pyatspi": None}), self.assertRaises(RuntimeError):
            bg.targets()
        self.frame.flags.add("ACTIVE")
        with self.assertRaises(RuntimeError):
            bg.targets()
        self.front.flags.remove("ACTIVE")
        self.assertEqual(bg.targets(), [])
        self.frame.flags.remove("ACTIVE")
        with self.assertRaises(RuntimeError):
            bg.targets()
        self.assertEqual(self.doc.reads, 0)

    def test_unsafe_roles_states_and_containers_are_not_read(self):
        for obj, field, values in (
            (self.app, "name", ["Terminal", "editor", "gedit-helper"]),
            (self.frame, "role", ["DIALOG", "TERMINAL"]),
            (self.pane, "role", ["TERMINAL", "PANEL", "PASSWORD_TEXT"]),
            (self.doc, "role", ["PASSWORD_TEXT", "TERMINAL", "ENTRY"]),
            (self.frame, "name", ["", "a\nb"]),
        ):
            for value in values:
                with patch.object(obj, field, value):
                    self.assertEqual(bg.targets(), [])
        for obj in (self.frame, self.pane, self.doc):
            for flags in (obj.flags - {"VISIBLE"}, obj.flags - {"SHOWING"}, obj.flags | {"FOCUSED"},
                          obj.flags | {"DEFUNCT"}, obj.flags | {"PROTECTED"}, obj.flags | {"ICONIFIED"}):
                with patch.object(obj, "flags", flags):
                    self.assertEqual(bg.targets(), [])
        for flags in (self.doc.flags - {"EDITABLE"}, self.doc.flags - {"MULTI_LINE"},
                      self.doc.flags | {"READ_ONLY"}, self.doc.flags | {"SINGLE_LINE"}):
            with patch.object(self.doc, "flags", flags):
                self.assertEqual(bg.targets(), [])
        self.assertEqual(self.doc.reads, 0)

    def test_multiple_documents_or_same_label_are_ambiguous(self):
        self.pane.children.append(document())
        self.assertEqual(bg.targets(), [])
        self.pane.children.pop()
        frame = Node("FRAME", Node("SCROLL_PANE", document()), name="Sample.txt")
        self.desktop.children.append(Node("APPLICATION", frame, name="gedit"))
        with self.assertRaises(RuntimeError):
            bg.targets()
        self.assertEqual(self.doc.reads, 0)

    def test_changed_document_title_selection_or_focus_never_retargets(self):
        for obj, field, replacement in (
            (self.pane, "children", [document()]),
            (self.frame, "name", "Different.txt"),
            (self.doc, "value", "γδ"),
            (self.doc, "selection", 1),
            (self.doc, "flags", self.doc.flags | {"FOCUSED"}),
            (self.frame, "flags", self.frame.flags | {"ACTIVE"}),
            (self.app, "children", [self.frame, Node("DIALOG")]),
        ):
            token = self.pick()
            with patch.object(obj, field, replacement), self.assertRaises(RuntimeError):
                bg.append(token, "z")
            self.assertEqual(self.doc.inserts, [])

    def test_last_read_loses_editability_or_acquires_selection(self):
        for attr, value in (("flags", self.doc.flags - {"EDITABLE"}), ("selection", 1)):
            token = self.pick()
            read = self.doc.getText
            original = getattr(self.doc, attr)
            last = self.doc.reads + 2

            def change(*args):
                result = read(*args)
                if self.doc.reads == last:
                    setattr(self.doc, attr, value)
                return result

            with patch.object(self.doc, "getText", change), self.assertRaises(RuntimeError):
                bg.append(token, "x")
            setattr(self.doc, attr, original)
            self.assertEqual(self.doc.inserts, [])

    def test_foreground_change_while_obtaining_editable_interface(self):
        token = self.pick()
        self.doc.on_editable = lambda: self.frame.flags.add("ACTIVE")
        with self.assertRaises(RuntimeError):
            bg.append(token, "x")
        self.assertEqual(self.doc.inserts, [])

    def test_partial_or_uncertain_result_is_never_retried_or_undone(self):
        for failure in ("false", "changed", "focus", "exception"):
            token = bg.targets()[0][0]

            def after():
                if failure == "changed":
                    self.doc.value = "other"
                elif failure == "focus":
                    self.frame.flags.add("ACTIVE")
                elif failure == "exception":
                    raise ValueError("private sentinel")

            self.doc.on_insert = after
            self.doc.result = failure != "false"
            self.doc.inserts.clear()
            with self.assertRaisesRegex(RuntimeError, "^background-unverified$") as failure_info:
                bg.append(token, "one")
            self.assertIsNone(failure_info.exception.__context__)
            self.frame.flags.discard("ACTIVE")
            with self.assertRaises(RuntimeError):
                bg.append(token, "one")
            self.assertEqual(len(self.doc.inserts), 1)
