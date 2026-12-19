"""Headless group scheduling with real GUI workers and no native editor I/O."""

from contextlib import contextmanager
from pathlib import Path
import sys
import threading
from threading import Thread as RealThread
import unittest
from unittest.mock import call, patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
    import test_gui
    from cloudy_portable import gui


class BackgroundGroups(unittest.TestCase):
    @contextmanager
    def preview(self, system="linux"):
        with patch.object(sys, "platform", system):
            case = self.case = test_gui.Preview()
            try:
                case.setUp()
                ui = self.ui = case.ui
                api = self.api = gui._editor_api()
                self.buttons = {c.kwargs["text"]: c.kwargs["command"] for c in case.tk.Button.call_args_list
                                if "command" in c.kwargs and "text" in c.kwargs}
                self.enter = dict(c.args for c in ui.entry.bind.call_args_list)["<Return>"]
                self.planner = case.guard(gui, "planner_for")
                self.capture = case.guard(gui, "_capture")
                self.append = case.guard(api, "append")
                # Keep the real process_key and cancel_pending. Only the picker
                # records are synthetic. Two different documents share PID 101.
                pids = (101, 102, 103, 104, 105, 101)
                self.words = [f"FixturePayload{i}" for i in range(len(pids))]
                labels = [f"FixtureDocument{i}" for i in range(len(pids))]
                with patch.object(api, "_pins" if system == "linux" else "_issued", {}):
                    if system == "linux":
                        self.tokens = [api._remember((object(), object(), object(), pid), label, "")
                                       for pid, label in zip(pids, labels)]
                    else:
                        self.tokens = [object() for _ in pids]
                        for i, (token, pid) in enumerate(zip(self.tokens, pids)):
                            api._issued[token] = api._Pin(i + 1, i + 10, pid, 1, 2, i, 0)
                    case.guard(api, "targets").return_value = list(zip(self.tokens, labels))
                    # Mimic the Tk side effects missing from the mocked widgets.
                    ui.entry.delete.side_effect = lambda *_: case.edit_draft("")
                    ui.editor_box.set.side_effect = lambda _: setattr(ui.editor_box.current, "return_value", -1)
                    ui._select_mode(False, True)
                    events, kind, scan, fetch = case.background.call_args.args
                    events.put((kind, scan, fetch()))
                    ui._poll()
                    self.assertEqual(len(ui.editors), len(pids))
                    yield
                    case.minimize.assert_not_called()
                    case.root.lift.assert_not_called()
                    case.root.deiconify.assert_not_called()
                    self.assertFalse(ui.desktop.mock_calls)
                    self.capture.assert_not_called()
                    self.planner.assert_not_called()
            finally:
                case.doCleanups()

    def choose(self, index):
        self.ui.editor_box.current.return_value = index
        self.case.edit_draft("Type " + self.words[index])

    def stage(self, count=4):
        ui = self.ui
        for i in range(count):
            self.choose(i)
            if i == 0:
                self.buttons["Add edit"]()
            else:
                self.enter()  # With staged edits, Enter on a draft adds it.
            self.assertEqual(len(ui._staged), i + 1)
            self.assertEqual(ui.entry.get(), "")
            self.assertIsNone(ui._selected_editor())
        self.assertFalse(ui.current or ui.pending or ui.recent)
        self.case.thread.assert_not_called()
        self.append.assert_not_called()
        return tuple(ui._staged)

    def run_edits(self, *, defer=False):
        self.enter()  # Only Enter with an empty draft runs the group.
        delay, start = self.case.root.after.call_args.args
        self.assertEqual(delay, 0)
        self.case.thread.assert_not_called()
        self.append.assert_not_called()
        if not defer:
            start()
        return start

    def complete(self, index, *, poll=True):
        worker = self.case.thread.call_args_list[index].kwargs
        self.assertIs(worker["target"], gui._execute)
        worker["target"](*worker["args"])
        if poll:
            self.ui._poll()

    def assert_finished(self, jobs, outcomes):
        ui = self.ui
        self.assertFalse(ui.current or ui.pending or ui._peers or ui._staged)
        self.assertTrue(all(job.text == "" for job in jobs))
        self.assertEqual(jobs[0].group, outcomes)
        self.assertFalse(ui.tray.update.call_args.kwargs["busy"])
        recent = ui.tray.update.call_args.kwargs["recent"]
        self.assertEqual(len(ui.recent), len(recent))
        self.assertTrue(all(task.category == "append" for task in recent))
        for surface in (ui.recent, ui.history_list.insert.call_args_list, ui.tray.mock_calls):
            for private in ("FixturePayload", "FixtureDocument", "FixtureError"):
                self.assertNotIn(private, repr(surface))

    def test_four_edits_wait_for_run_and_finish_in_reverse_without_disclosing_text(self):
        for system in ("win32", "linux"):
            with self.subTest(system=system), self.preview(system):
                ui = self.ui
                jobs = self.stage()
                self.assertEqual(ui.queue_size.get(), "4/4 ready")
                self.assertIn("Run 4", ui.run_button.configure.call_args.kwargs["text"])
                start = self.run_edits()
                self.assertEqual(self.case.thread.call_count, 4)
                self.assertEqual(ui.queue_size.get(), "4 running")
                self.assertFalse(ui.pending)
                for i in reversed(range(4)):
                    self.complete(i)
                    self.assertEqual(jobs[0].group, ["Running"] * i + ["Sent"] * (4 - i))
                    self.assertEqual(ui.tray.update.call_args.kwargs["busy"], i != 0)
                    self.assertEqual(len(ui.recent), 4 - i)
                    self.assertEqual(ui.queue_size.get(), f"{i} running" if i else "")
                self.assertEqual(self.append.call_args_list,
                                 [call(self.tokens[i], self.words[i]) for i in reversed(range(4))])
                self.assert_finished(jobs, ["Sent"] * 4)
                self.assertEqual(ui._message.call_args.args[0], "Edits complete")
                self.assertFalse(ui.editors)
                start()  # A stale Tk timer cannot replay the group.
                self.assertEqual(self.case.thread.call_count, 4)

    def test_changing_modes_mid_group_does_not_replace_the_active_pins(self):
        with self.preview():
            self.stage()
            self.run_edits()
            self.ui._select_mode(True)
            self.ui._select_mode(False, True)
            self.ui._scan_editors()
            self.assertIsNone(self.ui.target_scan)
            self.api.targets.assert_called_once_with()
            for i in range(4):
                self.complete(i)
            self.assertEqual(self.append.call_count, 4)

    def test_duplicate_process_and_fifth_document_cannot_change_or_run_group(self):
        with self.preview("win32"):
            ui = self.ui
            first, = self.stage(1)
            self.choose(5)
            ui._typed()
            self.assertEqual(ui._staged, [first])
            self.assertEqual(ui._message.call_args.args[0], "Pick another editor")
            for i in (1, 2, 3):
                self.choose(i)
                ui._typed()
            self.choose(4)
            for widget in (ui.add_edit, ui.run_button):
                self.assertEqual(widget.configure.call_args.kwargs["state"], "disabled")
            ui._stage_edit()
            ui._typed()
            self.assertEqual([j.target for j in ui._staged], self.tokens[:4])
            self.assertIn(self.words[4], ui.entry.get())
            self.assertFalse(ui.pending or ui.current)
            self.case.thread.assert_not_called()
            self.append.assert_not_called()

    def test_revoked_pin_before_run_cancels_all_four_without_dispatch(self):
        with self.preview("win32"):
            jobs = self.stage()
            self.api.cancel_pending(jobs[-1].target)
            self.enter()
            self.assertFalse(self.ui._staged or self.ui.pending or self.ui.current)
            self.assertTrue(all(not job.text for job in jobs))
            self.assertEqual(self.ui._message.call_args.args[0], "Editor changed")
            self.case.thread.assert_not_called()
            self.append.assert_not_called()

    def test_invalid_process_keys_are_refused_and_changed_pid_aborts_whole_group(self):
        with self.preview():
            ui = self.ui
            self.choose(0)
            for invalid in (None, True, 0, -2, "101"):
                with self.subTest(invalid=invalid), patch.object(self.api, "process_key", return_value=invalid):
                    ui._stage_edit()
                    self.assertFalse(ui._staged)
            jobs = self.stage()
            lookup = self.api.process_key
            with patch.object(self.api, "process_key",
                              side_effect=lambda token: 999 if token is self.tokens[2] else lookup(token)):
                ui._typed()
            self.assertFalse(ui.current or ui.pending or ui._staged)
            self.assertEqual(ui._message.call_args.args[0], "Editor changed")
            self.assertTrue(all(not job.text for job in jobs))
            self.case.thread.assert_not_called()
            self.append.assert_not_called()

    def test_staging_locks_rescan_and_voice_and_undo_or_mode_switch_forgets_text(self):
        with self.preview():
            ui = self.ui
            self.assertIs(ui._setup_target, ui.editor_box)
            self.assertEqual(ui.add_edit.configure.call_args.kwargs["state"], "disabled")
            self.choose(0)
            self.assertEqual(ui.add_edit.configure.call_args.kwargs["state"], "normal")
            first, second = self.stage(2)
            self.assertEqual(ui.undo_edit.configure.call_args.kwargs["state"], "normal")
            self.assertEqual(ui.scan_editors.configure.call_args.kwargs["state"], "disabled")
            ui._scan_editors()
            self.api.targets.assert_called_once_with()
            self.assertIsNone(ui.target_scan)
            self.choose(2)
            ui._start_mic()
            self.case.mic.assert_not_called()
            self.buttons["Undo add"]()
            self.assertEqual(second.text, "")
            self.assertEqual(ui._staged, [first])
            ui._select_mode(True)
            self.assertFalse(ui._staged)
            self.assertEqual(first.text, "")
            self.assertIs(ui._setup_target, ui.providers)
            self.case.thread.assert_not_called()
            self.append.assert_not_called()

    def test_stop_clears_staged_or_scheduled_edits_before_any_worker_starts(self):
        with self.preview():
            ui = self.ui
            staged = self.stage()
            self.case.edit_draft("Stop")
            ui._typed()
            self.assertFalse(ui._staged or ui.current or ui.pending or ui.recent)
            self.assertTrue(all(not job.text for job in staged))
            jobs = self.stage()
            start = self.run_edits(defer=True)
            ui._stop()
            start()
            self.assert_finished(jobs, ["Stopped"] * 4)
            self.assertFalse(ui._review_edit)
            self.case.thread.assert_not_called()
            self.append.assert_not_called()

    def test_tray_stop_preserves_completed_slot_and_revokes_only_outstanding_pins(self):
        with self.preview("win32"):
            ui = self.ui
            jobs = self.stage()
            self.run_edits()
            self.complete(0)
            self.assertIs(ui.current, jobs[1])
            self.case.tray_factory.call_args.args[0]("stop")
            ui._poll()
            self.assertEqual(self.api.process_key(self.tokens[0]), 101)
            for i in (3, 1, 2):
                self.assertTrue(jobs[i].cancel.is_set())
                with self.assertRaises(ValueError):
                    self.api.process_key(self.tokens[i])
                self.complete(i)
            self.append.assert_called_once_with(self.tokens[0], self.words[0])
            self.assert_finished(jobs, ["Sent", "Stopped", "Stopped", "Stopped"])
            self.assertTrue(ui._review_edit)
            self.assertEqual(ui.tray.update.call_args.kwargs["attention"], "edit")
            self.assertEqual(ui._message.call_args.args[0], "Check editors")

    def test_stop_before_poll_preserves_verified_leader_and_peer_and_cancels_the_rest(self):
        for system in ("win32", "linux"):
            with self.subTest(system=system), self.preview(system):
                ui = self.ui
                jobs = self.stage()
                self.run_edits()
                self.complete(2, poll=False)
                self.complete(0, poll=False)
                self.assertFalse(ui.recent)
                with patch.object(self.api, "cancel_pending", wraps=self.api.cancel_pending) as revoke:
                    ui._stop()
                    self.assertCountEqual(revoke.call_args_list, [call(self.tokens[i]) for i in (1, 3)])
                self.assertEqual([job.cancel.is_set() for job in jobs], [False, True, False, True])
                ui._poll()
                self.assertIs(ui.current, jobs[1])
                self.complete(3)
                self.complete(1)
                self.assert_finished(jobs, ["Sent", "Stopped", "Sent", "Stopped"])
                self.assertEqual(self.append.call_count, 2)
                self.assertEqual(len(ui.recent), 4)

    def test_stop_when_worker_is_about_to_post_does_not_revoke_verified_append(self):
        with self.preview("win32"):
            ui = self.ui
            jobs = self.stage(1)
            self.run_edits()
            posting = threading.Event()
            release = threading.Event()

            class Mailbox:
                def put(self, event):
                    posting.set()
                    if release.wait(5):
                        ui.events.put(event)

            worker = RealThread(target=gui._execute, args=(ui.desktop, jobs[0], Mailbox()))
            worker.start()
            try:
                self.assertTrue(posting.wait(5))
                ui._stop()
                self.assertFalse(ui.recent)
                self.assertEqual(self.api.process_key(self.tokens[0]), 101)
            finally:
                release.set()
                worker.join(5)
            self.assertFalse(worker.is_alive())
            ui._poll()
            self.assert_finished(jobs, ["Sent"])
            self.assertFalse(ui._review_edit)

    def test_pin_revoked_after_run_before_dispatch_changes_only_that_slot(self):
        with self.preview("win32"):
            jobs = self.stage(2)
            self.run_edits()
            self.api.cancel_pending(self.tokens[1])
            self.complete(1)
            self.complete(0)
            self.append.assert_called_once_with(self.tokens[0], self.words[0])
            self.assert_finished(jobs, ["Sent", "Target changed"])
            self.assertFalse(self.ui._review_edit)

    def test_stop_keeps_queued_startup_failure_changed_target_unverified_and_success_distinct(self):
        with self.preview():
            ui = self.ui
            jobs = self.stage()
            self.case.thread.return_value.start.side_effect = [None, RuntimeError("FixtureError"), None, None]
            self.append.side_effect = [
                RuntimeError("background-unverified"), None, RuntimeError("background-changed")
            ]
            self.run_edits()
            for i in (3, 0, 2):
                self.complete(i, poll=False)
            with patch.object(ui, "_speak_status") as speak:
                ui._stop()
                ui._poll()
                speak.assert_not_called()
            self.assertEqual(self.append.call_count, 3)
            self.assert_finished(jobs, ["Sent", "Check setup", "Target changed", "Check result"])
            self.assertEqual([task.outcome for task in ui.tray.update.call_args.kwargs["recent"]],
                             ["changed", "sent", "unverified", "failed"])
            self.assertTrue(ui._review_edit)
            status, details = ui._message.call_args.args
            self.assertEqual(status, "Check editors")
            self.assertIn("could not start", details)
            self.assertNotIn("Fixture", details)

    def test_thread_construction_failure_retires_every_slot_and_unlocks_setup(self):
        with self.preview("win32"):
            ui = self.ui
            jobs = self.stage()
            self.case.thread.side_effect = RuntimeError("FixtureError")
            start = self.run_edits()
            ui._stop()
            start()  # A failed startup has a terminal result even before Tk polls it.
            self.assertEqual(self.case.thread.call_count, 4)
            ui._poll()
            self.append.assert_not_called()
            self.assert_finished(jobs, ["Check setup"] * 4)
            self.assertEqual(len(ui.recent), 4)
            self.assertIs(ui._setup_target, ui.editor_box)
            self.assertEqual(ui.scan_editors.configure.call_args.kwargs["state"], "normal")
            self.assertEqual(ui._message.call_args.args[0], "Check editors")

    def test_worker_start_failure_and_editor_error_preserve_successes_in_staging_order(self):
        with self.preview():
            ui = self.ui
            jobs = self.stage()
            self.case.thread.return_value.start.side_effect = [RuntimeError("FixtureError"), None, None, None]

            def write(token, text):
                if token is self.tokens[2]:
                    raise RuntimeError("FixtureError " + text)

            self.append.side_effect = write
            self.run_edits()
            ui._poll()
            self.assertIs(ui.current, jobs[1])
            self.assertEqual(jobs[0].group, ["Check setup", "Running", "Running", "Running"])
            for i in (2, 3, 1):
                self.complete(i)
            self.assertEqual(self.append.call_args_list,
                             [call(self.tokens[i], self.words[i]) for i in (2, 3, 1)])
            self.assert_finished(jobs, ["Check setup", "Sent", "Check result", "Sent"])
            status, details = ui._message.call_args.args
            self.assertEqual(status, "Check editors")
            self.assertTrue(ui._review_edit)
            self.assertIn("1. Check setup  ·  2. Sent  ·  3. Check result  ·  4. Sent", details)
            self.assertNotIn("Fixture", details)
            self.assertEqual(len(ui.recent), 4)

    def test_queued_guide_waits_for_last_peer_and_duplicate_completion_cannot_advance_it(self):
        with self.preview():
            ui = self.ui
            jobs = self.stage()
            self.run_edits()
            ui._select_mode(True)
            self.case.edit_draft("New tab")
            self.enter()
            following, = ui.pending
            self.assertTrue(following.guide)
            for i in (0, 2, 1):
                self.complete(i)
                self.assertIs(ui.pending[0], following)
                self.assertEqual(self.case.thread.call_count, 4)
                self.assertFalse(ui._apply_speech_choice(gui.SpeechChoice()))
            self.assertIs(ui.current, jobs[3])
            self.case.finish(jobs[0])
            self.assertIs(ui.current, jobs[3])
            self.assertEqual(len(ui.recent), 3)
            self.complete(3)
            self.assertIs(ui.current, following)
            self.assertFalse(ui.pending or ui._peers)
            self.assertEqual(self.case.thread.call_count, 4)
            self.assertEqual(len(ui.recent), 4)
            self.assertEqual(jobs[0].group, ["Sent"] * 4)
            ui._stop()
            ui._start(following)
            self.assertIsNone(ui.current)

    def test_four_real_workers_overlap_in_append_and_stop_can_revoke_all_before_delivery(self):
        for system, stop in (("linux", False), ("linux", True), ("win32", False), ("win32", True)):
            with self.subTest(system=system, stop=stop), self.preview(system):
                ui = self.ui
                jobs = self.stage()
                threads, entered, delivered = [], [], []
                expected = list(zip(self.tokens[:4], self.words[:4]))
                lock = threading.Lock()
                ready = threading.Barrier(5, timeout=5)  # Four workers plus this test thread.
                release = threading.Event()

                def make_thread(**kwargs):
                    thread = RealThread(**kwargs)
                    threads.append(thread)
                    return thread

                def append(token, text):
                    with lock:
                        entered.append((threading.get_ident(), token, text))
                    ready.wait()
                    if not release.wait(5):
                        raise RuntimeError("test timed out")
                    self.api.process_key(token)  # Final pin check after any cancellation.
                    with lock:
                        delivered.append((token, text))

                self.case.thread.side_effect = make_thread
                with patch.object(self.api, "append", append):
                    try:
                        self.run_edits()
                        ready.wait()
                        self.assertEqual(len({ident for ident, _, _ in entered}), 4)
                        self.assertCountEqual([(t, w) for _, t, w in entered], expected)
                        self.assertFalse(ui.recent)
                        self.assertIsNone(ui._setup_target)
                        for widget in (ui.providers, ui.editor_box, ui.scan_editors, ui.add_edit, ui.undo_edit):
                            self.assertEqual(widget.configure.call_args.kwargs["state"], "disabled")
                        if stop:
                            ui._stop()
                    finally:
                        release.set()
                        for thread in threads:
                            thread.join(5)
                self.assertFalse(any(thread.is_alive() for thread in threads))
                ui._poll()
                self.assertCountEqual(delivered, [] if stop else expected)
                self.assert_finished(jobs, ["Stopped" if stop else "Sent"] * 4)
                self.assertEqual(len(ui.recent), 4)
                self.assertIs(ui._setup_target, ui.editor_box)
                self.assertEqual(ui.scan_editors.configure.call_args.kwargs["state"], "normal")
