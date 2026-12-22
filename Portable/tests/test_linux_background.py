"""Synthetic accessibility objects only. No desktop, native module or session bus."""

from concurrent.futures import ThreadPoolExecutor
import importlib.util
import os
from pathlib import Path
import sys
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


_path = Path(__file__).resolve().parents[1] / "cloudy_portable" / "linux_background.py"
_spec = importlib.util.spec_from_file_location("cloudy_portable._background_test", _path)
bg = importlib.util.module_from_spec(_spec)
with patch.object(sys, "path", [str(_path.parents[1]), *sys.path]):
    from cloudy_portable import linux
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


def application(pid, name, frame):
    app = Node("APPLICATION", frame, name=name)
    pending = [app]
    while pending:
        node = pending.pop()
        node.get_process_id = lambda: pid
        pending.extend(node.children)
    return app


class BackgroundTests(unittest.TestCase):
    def setUp(self):
        self.doc = document()
        self.pane = Node("SCROLL_PANE", self.doc)
        self.frame = Node("FRAME", Node("PANEL", self.pane), name="Sample.txt")
        self.app = application(101, "gedit", self.frame)
        self.front = Node("FRAME", states=("ACTIVE",))
        self.other = application(201, "Other", self.front)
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
                     patch.object(linux, "_X11"),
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

    def add_editor(self, pid, title):
        doc = document()
        frame = Node("FRAME", Node("SCROLL_PANE", doc), name=title)
        self.desktop.children.append(application(pid, "gedit", frame))
        return doc

    def test_process_key_is_local_positive_and_only_for_live_pins(self):
        token = self.pick()
        with patch.object(bg, "_api", side_effect=AssertionError("unexpected bus probe")), \
                patch.object(self.app, "get_process_id", side_effect=AssertionError("unexpected PID probe")):
            self.assertEqual(bg.process_key(token), 101)
            for bad in (object(), 101, [], None, bg._Token()):
                with self.assertRaises(ValueError):
                    bg.process_key(bad)
        bg.append(token, "!")
        with self.assertRaises(ValueError):
            bg.process_key(token)
        fresh = bg.targets()[0][0]
        self.assertEqual(bg.process_key(fresh), 101)
        bg.cancel_pending(fresh)
        bg.cancel_pending(fresh)
        with self.assertRaises(ValueError):
            bg.process_key(fresh)
        with self.assertRaises(RuntimeError):
            bg.append(fresh, "never")
        self.assertEqual(len(self.doc.inserts), 1)

    def test_missing_invalid_and_foreground_pids_never_offer_targets(self):
        for node in (self.app, self.frame, self.doc):
            with patch.object(node, "get_process_id", None):
                self.assertEqual(bg.targets(), [])
        for bad in (False, True, -1, 0, "101"):
            with patch.object(self.app, "get_process_id", return_value=bad), self.assertRaises(RuntimeError):
                bg.targets()
        with patch.object(self.app, "get_process_id", return_value=201):
            self.assertEqual(bg.targets(), [])
        with patch.object(self.other, "get_process_id", None), self.assertRaises(RuntimeError):
            bg.targets()
        self.assertEqual(self.doc.reads, 0)

    def test_four_independent_instances_overlap_readback_and_reject_a_fifth(self):
        docs = [self.doc] + [self.add_editor(pid, f"{pid}.txt") for pid in range(102, 106)]
        tokens = [token for token, _ in bg.targets()]
        self.assertEqual([bg.process_key(token) for token in tokens], list(range(101, 106)))
        self.desktop.children.reverse()
        # Force all four AT-SPI clients to report the old text once. Each
        # worker must release the shared registry before its polling interval.
        waiting = threading.Barrier(5, timeout=3)
        release = threading.Event()

        def pause(_):
            waiting.wait()
            release.wait(3)

        for doc in docs[:4]:
            doc.on_insert = lambda doc=doc: setattr(doc, "value", "αβ")
        with patch.object(bg.time, "sleep", side_effect=pause), ThreadPoolExecutor(4) as pool:
            jobs = [pool.submit(bg.append, token, str(i)) for i, token in enumerate(tokens[:4])]
            try:
                waiting.wait()
                self.assertEqual(bg.targets(), [(tokens[4], "gedit — 105.txt")])
                with self.assertRaisesRegex(RuntimeError, "background-busy"):
                    bg.append(tokens[4], "never")
                self.assertFalse(docs[4].inserts)
                for i, doc in enumerate(docs[:4]):
                    doc.value = "αβ" + str(i)
            finally:
                release.set()
            for job in jobs:
                self.assertIsNone(job.result(timeout=3))
        for i, doc in enumerate(docs[:4]):
            self.assertEqual(doc.inserts, [(2, str(i), 1)])
        bg.append(tokens[4], "ok")
        self.assertEqual(docs[4].value, "αβok")

    def test_same_pid_and_token_cannot_race_a_native_insert(self):
        second = self.add_editor(101, "Different.txt")
        first, other = [token for token, _ in bg.targets()]
        entered, release = threading.Event(), threading.Event()

        def blocked():
            entered.set()
            release.wait(3)

        self.doc.on_insert = blocked
        with ThreadPoolExecutor(1) as pool:
            job = pool.submit(bg.append, first, "!")
            try:
                self.assertTrue(entered.wait(3))
                for token in (first, other):
                    self.assertEqual(bg.process_key(token), 101)
                    with self.assertRaisesRegex(RuntimeError, "background-busy"):
                        bg.append(token, "never")
                bg.cancel_pending(first)
            finally:
                release.set()
            with self.assertRaisesRegex(RuntimeError, "background-unverified"):
                job.result(timeout=3)
        self.assertEqual(self.doc.inserts, [(2, "!", 1)])
        self.assertFalse(second.inserts)
        with self.assertRaises(ValueError):
            bg.process_key(first)
        bg.append(other, "ok")
        self.assertEqual(second.value, "αβok")

    def test_cancel_during_last_read_prevents_write_without_blocking_another_pid(self):
        second = self.add_editor(102, "Different.txt")
        first, other = [token for token, _ in bg.targets()]
        original = self.doc.getText

        def interrupt(*args):
            text = original(*args)
            if self.doc.reads == 3:
                bg.cancel_pending(first)
            return text

        self.doc.getText = interrupt
        with self.assertRaisesRegex(RuntimeError, "background-changed"):
            bg.append(first, "never")
        self.assertFalse(self.doc.inserts)
        bg.append(other, "ok")
        self.assertEqual(second.value, "αβok")
        self.assertEqual(self.doc.reads, 3)
        fresh = bg.targets()[0][0]
        self.assertIsNot(fresh, first)
        bg.append(fresh, "!")
        self.assertEqual(self.doc.value, "αβ!")

    def test_cancelling_waiter_does_not_need_the_busy_native_registry(self):
        second = self.add_editor(102, "Other.txt")
        first, other = [token for token, _ in bg.targets()]
        entered, release, waiting = threading.Event(), threading.Event(), threading.Event()
        access = bg._native_for

        def blocked():
            entered.set()
            release.wait(3)

        def observe(token):
            if token is other:
                waiting.set()
            return access(token)

        self.doc.on_editable = blocked
        with patch.object(bg, "_native_for", side_effect=observe), ThreadPoolExecutor(2) as pool:
            running = pool.submit(bg.append, first, "a")
            try:
                self.assertTrue(entered.wait(2))
                blocked_job = pool.submit(bg.append, other, "b")
                self.assertTrue(waiting.wait(2))
                bg.cancel_pending(other)
                with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
                    blocked_job.result(timeout=1)
                self.assertFalse(running.done())
                self.assertEqual(second.reads, 1)  # Only the picker's read.
            finally:
                release.set()
            self.assertIsNone(running.result(timeout=2))
        self.assertEqual(self.doc.value, "αβa")
        self.assertFalse(second.inserts)

    def test_focus_during_readback_stops_only_the_new_foreground_process(self):
        second = self.add_editor(102, "Other.txt")
        first, other = [token for token, _ in bg.targets()]
        self.doc.on_insert = lambda: setattr(self.doc, "value", "αβ")

        def switch_focus(_):
            self.front.flags.discard("ACTIVE")
            self.frame.flags.add("ACTIVE")
            self.doc.value = "αβ!"
            bg.append(other, "ok")

        with patch.object(bg.time, "sleep", side_effect=switch_focus), \
                self.assertRaisesRegex(RuntimeError, "^background-unverified$"):
            bg.append(first, "!")
        self.assertEqual(self.doc.inserts, [(2, "!", 1)])
        self.assertEqual(second.value, "αβok")
        self.assertIn("ACTIVE", self.frame.flags)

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
        self.desktop.children.append(application(102, "gedit", clone))
        registry = Mock(side_effect=[Node("DESKTOP", self.other), self.desktop])
        self.api.Registry.getDesktop = registry
        with patch.object(bg.time, "sleep") as pause, self.assertRaisesRegex(RuntimeError, "background-unavailable"):
            bg.targets()
        pause.assert_called_once()
        self.assertEqual(self.doc.reads, 0)

    def test_first_scan_waits_for_each_registered_editor_to_publish_its_frame(self):
        second = self.add_editor(102, "Other.txt")
        partial = Node("DESKTOP", self.other, self.app, Node("APPLICATION", name="gedit"))
        self.api.Registry.getDesktop = Mock(side_effect=[partial, self.desktop])

        def between_scans(delay):
            self.assertFalse(bg._native.locked())
            self.assertEqual((self.doc.reads, second.reads), (0, 0))

        with patch.object(bg.time, "sleep", side_effect=between_scans) as pause:
            rows = bg.targets()
        pause.assert_called_once_with(0.1)
        self.assertEqual([bg.process_key(token) for token, _ in rows], [101, 102])
        self.assertEqual((self.doc.reads, second.reads), (1, 1))

    def test_late_frame_with_duplicate_title_cannot_offer_the_first_editor(self):
        duplicate = self.add_editor(102, "Sample.TXT")
        partial = Node("DESKTOP", self.other, self.app, Node("APPLICATION", name="gedit"))
        self.api.Registry.getDesktop = Mock(side_effect=[partial, self.desktop])
        with self.assertRaisesRegex(RuntimeError, "^background-unavailable$"):
            bg.targets()
        self.assertEqual((self.doc.reads, duplicate.reads), (0, 0))

    def test_windowless_peer_cannot_block_a_ready_editor_past_the_existing_budget(self):
        self.desktop.children.append(Node("APPLICATION", name="gedit"))
        with patch.object(bg.time, "sleep") as pause:
            self.pick()
            self.assertEqual(pause.call_count, 3)
            self.desktop.children[-1].name = "Other"
            pause.reset_mock()
            self.pick()
            pause.assert_not_called()

    def test_duplicate_instance_labels_exclude_only_the_ambiguous_pins(self):
        other = self.add_editor(102, "Unique.txt")
        first, second = [token for token, _ in bg.targets()]
        duplicate = self.add_editor(103, "sample.TXT")
        self.assertEqual(bg.targets(), [(second, "gedit — Unique.txt")])
        with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
            bg.append(first, "never")
        bg.append(second, "ok")
        self.assertEqual(other.value, "αβok")
        self.assertEqual((self.doc.reads, duplicate.reads), (1, 0))
        self.assertFalse(self.doc.inserts or duplicate.inserts)

    def test_unusable_editor_does_not_hide_an_independent_document(self):
        doc = document("selected")
        doc.selection = 1
        frame = Node("FRAME", Node("SCROLL_PANE", doc), name="Other.txt")
        self.desktop.children.insert(0, application(102, "mousepad", frame))
        bg.append(self.pick(), "!")
        self.assertEqual(self.doc.value, "αβ!")
        self.assertEqual(doc.inserts, [])
        self.assertEqual(doc.reads, 0)

    def test_oversized_peer_tree_does_not_hide_a_ready_editor(self):
        peer = self.add_editor(102, "Other.txt")
        frame = self.desktop.children[-1].children[0]
        frame.children.extend(Node("PANEL") for _ in range(256))
        bg.append(self.pick(), "!")
        self.assertEqual(self.doc.value, "αβ!")
        self.assertEqual(peer.reads, 0)
        self.assertFalse(peer.inserts)

    def test_oversized_tree_still_blocks_an_ambiguous_or_pinned_editor(self):
        token = self.pick()
        self.frame.children.extend(Node("PANEL") for _ in range(256))
        with self.assertRaisesRegex(RuntimeError, "^background-unavailable$"):
            bg.targets()
        with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
            bg.append(token, "never")
        self.assertFalse(self.doc.inserts)
        duplicate = self.add_editor(102, "Sample.txt")
        with self.assertRaisesRegex(RuntimeError, "^background-unavailable$"):
            bg.targets()
        self.assertEqual(duplicate.reads, 0)

    def test_picker_discards_only_editor_changed_during_text_read(self):
        peer = self.add_editor(102, "Other.txt")
        read = self.doc.getText
        for node, attr, changed in (
            (self.frame, "name", "Switched.txt"),
            (self.frame, "flags", self.frame.flags - {"VISIBLE"}),
            (self.frame, "flags", self.frame.flags | {"PROTECTED"}),
            (self.frame, "flags", self.frame.flags | {"DEFUNCT"}),
            (self.doc, "flags", self.doc.flags | {"FOCUSED"}),
            (self.app, "children", [self.frame, Node("DIALOG")]),
        ):
            def switch(*args):
                value = read(*args)
                setattr(node, attr, changed)
                return value

            with self.subTest(attr=attr, changed=changed), patch.object(node, attr, getattr(node, attr)), \
                    patch.object(self.doc, "getText", switch):
                rows = bg.targets()
                self.assertEqual([(bg.process_key(t), label) for t, label in rows],
                                 [(102, "gedit — Other.txt")])
        self.assertFalse(self.doc.inserts or peer.inserts)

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
            for node in (self.app, self.frame, self.doc):
                del node.get_process_id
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
        self.desktop.children.append(application(102, "Mousepad", frame))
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

    def test_final_registry_walk_cannot_turn_an_append_into_a_middle_insert(self):
        for change, replacement in (("value", "αβnew"), ("value", "γδ"), ("selection", 1)):
            with self.subTest(change=change, replacement=replacement):
                token = self.pick()
                calls = 0

                def desktop(_):
                    nonlocal calls
                    calls += 1
                    if calls == 2:  # The desktop-wide recheck can take several bus round trips.
                        setattr(self.doc, change, replacement)
                    return self.desktop

                with patch.object(self.api.Registry, "getDesktop", desktop), \
                        patch.object(self.doc, change, getattr(self.doc, change)), \
                        self.assertRaisesRegex(RuntimeError, "^background-changed$"):
                    bg.append(token, "!")
                self.assertFalse(self.doc.inserts)
                with self.assertRaises(ValueError):
                    bg.process_key(token)

    def test_title_change_during_document_walk_blocks_only_that_pinned_editor(self):
        other = self.add_editor(102, "Other.txt")
        first, second = [token for token, _ in bg.targets()]
        owner = self.doc.get_process_id
        lookups = 0

        def renamed():
            nonlocal lookups
            lookups += 1
            if lookups == 2:
                self.frame.name = "Switched.txt"
            return owner()

        with patch.object(self.doc, "get_process_id", renamed):
            with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
                bg.append(first, "never")
            bg.append(second, "ok")
        self.assertFalse(self.doc.inserts)
        self.assertEqual(other.value, "αβok")

    def test_title_change_during_readback_cannot_confirm_or_replay_an_edit(self):
        token = self.pick()
        read = self.doc.getText

        def renamed(*args):
            value = read(*args)
            if self.doc.inserts:
                self.frame.name = "Switched.txt"
            return value

        with patch.object(self.doc, "getText", renamed), \
                self.assertRaisesRegex(RuntimeError, "^background-unverified$"):
            bg.append(token, "!")
        self.assertEqual(self.doc.inserts, [(2, "!", 1)])
        with self.assertRaises(ValueError):
            bg.process_key(token)

    def cache_title_until_refresh(self, switch_at):
        # The proxy only exposes a title change after invalidating its cache.
        current_title = self.frame.name
        read = self.doc.getText

        def switch(*args):
            nonlocal current_title
            value = read(*args)
            if self.doc.reads == switch_at:
                current_title = "Switched.txt"
            return value

        self.doc.getText = switch
        self.frame.clear_cache = lambda: setattr(self.frame, "name", current_title)

    def test_cached_title_change_during_final_read_blocks_insert(self):
        token = self.pick()
        self.cache_title_until_refresh(self.doc.reads + 3)
        with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
            bg.append(token, "!")
        self.assertFalse(self.doc.inserts)

    def test_cached_title_change_during_picker_read_does_not_issue_stale_label(self):
        self.cache_title_until_refresh(1)
        self.add_editor(102, "Other.txt")
        self.assertEqual([label for _, label in bg.targets()], ["gedit — Other.txt"])

    def test_last_buffer_read_must_still_belong_to_the_same_editor(self):
        for node, attr, changed in (
            (self.frame, "children", self.frame.children + [Node("DIALOG")]),
            (self.app, "children", [self.frame, Node("DIALOG")]),
            (self.pane, "children", [document()]),
            (self.doc, "get_process_id", lambda: 999),
        ):
            token = self.pick()
            read = self.doc.getText
            final_read = self.doc.reads + 3

            def change(*args):
                value = read(*args)
                if self.doc.reads == final_read:
                    setattr(node, attr, changed)
                return value

            with self.subTest(role=node.role, attr=attr), patch.object(node, attr, getattr(node, attr)), \
                    patch.object(self.doc, "inserts", []), patch.object(self.doc, "getText", change):
                with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
                    bg.append(token, "never")
                self.assertFalse(self.doc.inserts)
                with self.assertRaises(ValueError):
                    bg.process_key(token)

    def test_dialog_during_readback_is_unverified_and_does_not_block_a_peer(self):
        peer = self.add_editor(102, "Other.txt")
        first, other = [token for token, _ in bg.targets()]
        read = self.doc.getText

        def show_dialog(*args):
            value = read(*args)
            if self.doc.inserts:
                self.frame.children.append(Node("DIALOG"))
            return value

        with patch.object(self.doc, "getText", show_dialog), \
                self.assertRaisesRegex(RuntimeError, "^background-unverified$"):
            bg.append(first, "!")
        with self.assertRaises(ValueError):
            bg.process_key(first)
        self.assertEqual(self.doc.inserts, [(2, "!", 1)])
        bg.append(other, "ok")
        self.assertEqual(peer.value, "αβok")

    def test_growth_during_hierarchy_recheck_cannot_insert_into_the_middle(self):
        token = self.pick()
        child = self.frame.getChildAtIndex
        last_read = self.doc.reads + 3

        def grow(index):
            if self.doc.reads == last_read:
                self.doc.value = "αβnew"
            return child(index)

        with patch.object(self.frame, "getChildAtIndex", grow), \
                self.assertRaisesRegex(RuntimeError, "^background-changed$"):
            bg.append(token, "never")
        self.assertEqual(self.doc.value, "αβnew")
        self.assertFalse(self.doc.inserts)

    def test_cached_title_change_during_readback_cannot_confirm_delivery(self):
        token = self.pick()
        self.cache_title_until_refresh(self.doc.reads + 4)
        with self.assertRaisesRegex(RuntimeError, "^background-unverified$"):
            bg.append(token, "!")
        self.assertEqual(self.doc.inserts, [(2, "!", 1)])
        with self.assertRaises(ValueError):
            bg.process_key(token)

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

    def test_xwayland_server_blocks_even_an_active_accessibility_registry(self):
        token = self.pick()
        reads = self.doc.reads
        with patch.object(linux, "_X11", side_effect=linux._Unavailable("wayland")), \
                patch.object(self.api.Registry, "getDesktop", wraps=self.api.Registry.getDesktop) as registry:
            with self.assertRaisesRegex(RuntimeError, "^background-unavailable$"):
                bg.targets()
            with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
                bg.append(token, "never")
            registry.assert_not_called()
        self.assertEqual(self.doc.reads, reads)
        self.assertFalse(self.doc.inserts)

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
        self.desktop.children.append(application(102, "gedit", frame))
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
