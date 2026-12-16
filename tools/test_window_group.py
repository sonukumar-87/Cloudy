"""Offline four-app MCP integration test. Run python3 -IB tools/test_window_group.py [--bundle]."""

import argparse
import asyncio
from contextlib import suppress
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
APPS = ("1 North", "2 East", "3 South", "4 West")
WORKSPACES = {app: f"CAFE0000-0000-4000-8000-{i:012d}" for i, app in enumerate(APPS, 1)}
SNAPSHOTS = {app: f"feed0000-0000-4000-8000-{i:012d}" for i, app in enumerate(APPS, 1)}
VERSION = "2025-11-25"


def command(bundle, endpoint):
    node = shutil.which("node")
    if not node:
        raise RuntimeError("This integration test requires Node on PATH.")
    base = ROOT / ("Build/Cloudy.app/Contents/Resources" if bundle else "tools")
    broker = base / ("cloudy-windows.mjs" if bundle else "WindowMCP/cloudy-windows.mjs")
    # The broker locates its own adapter relative to its module URL.
    for path in (broker, base / "cloudy-mcp"):
        if path.resolve(strict=True) != path or not path.is_file():
            raise ValueError(f"Expected a regular, non-symlinked helper at {path}")
    argv = [os.path.abspath(node), str(broker), "--socket", str(endpoint)]
    for app in APPS:
        argv.extend(["--app", app, WORKSPACES[app]])
    return argv


class WindowGroupTests(unittest.IsolatedAsyncioTestCase):
    bundle = False

    async def test_four_active_apps(self):
        await self.run_group(self.exercise)

    async def test_four_windows_keep_action_receipts_separate(self):
        await self.run_group(self.receipts)

    async def test_cancelled_backlog_and_zero_id_leave_windows_available(self):
        await self.run_group(self.cancel_backlog)

    async def run_group(self, exercise):
        scratch = ROOT / ".build"
        self.assertFalse(scratch.is_symlink())
        scratch.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(prefix="wg-", dir=str(scratch))
        self.addCleanup(temp.cleanup)
        endpoint = Path(temp.name) / "peer.sock"
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(self.listener.close)
        self.listener.bind(str(endpoint))
        endpoint.chmod(0o600)
        self.listener.listen(8)
        self.listener.setblocking(False)

        self.proc = await asyncio.create_subprocess_exec(
            *command(self.bundle, endpoint), cwd=temp.name, start_new_session=True,
            env={"HOME": temp.name, "TMPDIR": temp.name, "PATH": "/usr/bin:/bin"},
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE)
        try:
            await asyncio.wait_for(self.initialize(), timeout=8)
            # Keep the entire exercise below the adapter's 15-second socket timeout.
            await asyncio.wait_for(exercise(), timeout=10)
            self.proc.stdin.close()
            out, err = await asyncio.wait_for(self.proc.communicate(), timeout=5)
            self.assertEqual((self.proc.returncode, out, err), (0, b"", b""))
            with self.assertRaises(ProcessLookupError, msg="Window adapters survived broker EOF"):
                os.killpg(self.proc.pid, 0)
        except BaseException:
            # Only force-stop the dedicated group on failure, including a deadline.
            with suppress(ProcessLookupError):
                os.killpg(self.proc.pid, signal.SIGKILL)
            await asyncio.wait_for(self.proc.wait(), timeout=3)
            raise

        # A cancelled call, retry or rejected request must never reach the peer.
        with self.assertRaises(BlockingIOError):
            extra, _ = self.listener.accept()
            extra.close()

    def send(self, method, request_id=None, **params):
        frame = {"jsonrpc": "2.0", "method": method, "params": params}
        if request_id is not None:
            frame["id"] = request_id
        self.proc.stdin.write((json.dumps(frame) + "\n").encode())

    def call(self, request_id, tool, app, **arguments):
        self.send("tools/call", request_id, name=tool, arguments={"app": app, **arguments})

    async def result(self, request_id):
        await self.proc.stdin.drain()
        line = await self.proc.stdout.readline()
        self.assertTrue(line, f"Broker exited waiting for {request_id}")
        for workspace in WORKSPACES.values():
            self.assertNotIn(workspace.encode(), line.upper())
        frame = json.loads(line)
        self.assertEqual(frame["jsonrpc"], "2.0")
        self.assertEqual(frame["id"], request_id, frame)
        self.assertNotIn("error", frame)
        return frame["result"]

    async def initialize(self):
        self.send("initialize", 1, protocolVersion=VERSION, capabilities={},
                  clientInfo={"name": "four-app-fixture", "version": "1"})
        hello = await self.result(1)
        self.assertEqual(hello["protocolVersion"], VERSION)
        self.assertEqual(hello["serverInfo"]["name"], "cloudy-windows")
        self.send("notifications/initialized")
        self.send("tools/list", 2)
        listing = await self.result(2)
        self.assertEqual([tool["name"] for tool in listing["tools"]], ["observe", "act"])
        for tool in listing["tools"]:
            schema = tool["inputSchema"]
            self.assertIn("app", schema["required"])
            self.assertEqual(schema["properties"]["app"]["enum"], list(APPS))
            self.assertNotIn("workspace", schema["properties"])

    async def barrier(self, tool, expected):
        # Hold every connection unanswered until all distinct workspaces arrive.
        # A serial broker cannot pass by completing requests one at a time.
        pending = {WORKSPACES[app]: app for app in expected}
        live = {}
        while pending:
            try:
                accept = asyncio.get_running_loop().sock_accept(self.listener)
                conn, _ = await asyncio.wait_for(accept, timeout=5)
            except asyncio.TimeoutError:
                self.fail(f"{tool} barrier still waiting for {list(pending.values())}")
            reader, writer = await asyncio.open_unix_connection(sock=conn)
            self.addCleanup(writer.close)
            request = json.loads(await reader.readline())
            workspace = request["arguments"]["workspace"]
            self.assertIn(workspace, pending, request)
            app = pending.pop(workspace)
            self.assertEqual(request, {"tool": tool, "arguments": {
                "workspace": workspace, **expected[app]}})
            live[app] = (reader, writer)
        return live

    async def release(self, connection, request_id, text, ok=True):
        reader, writer = connection
        writer.write((json.dumps({"ok": ok, "text": text}) + "\n").encode())
        await writer.drain()
        self.assertEqual(await reader.read(1), b"")
        writer.close()
        self.assertEqual(await self.result(request_id), {
            "isError": not ok, "content": [{"type": "text", "text": text}]})

    async def receipts(self):
        first, second, third, fourth = APPS
        outcomes = {
            first: {"state": "partial", "attempted": 2, "acknowledged": 1},
            second: {"state": "refused", "attempted": 0, "acknowledged": 0},
            third: {"state": "uncertain", "attempted": 1, "acknowledged": 0},
        }
        args = {app: {"snapshot": SNAPSHOTS[app],
                      "actions": [{"type": "press", "index": i} for i in (1, 2)]}
                for app in APPS}
        for app in APPS:
            self.call(app, "act", app, **args[app])
        writes = await self.barrier("act", args)
        for app in (third, fourth, second, first):
            if app == fourth:
                await self.release(writes[app], app, "Done")
                continue
            reader, writer = writes[app]
            receipt = outcomes[app]
            wire = {"ok": False, "text": "Stopped " + app, "receipt": receipt}
            writer.write((json.dumps(wire) + "\n").encode())
            await writer.drain()
            self.assertEqual(await reader.read(1), b"")
            writer.close()
            result = await self.result(app)
            self.assertIs(result["isError"], True)
            self.assertEqual(result["_meta"], {"cloudyAction": {
                **receipt, "requiresFreshObservation": True, "retrySafe": False}})
            self.assertTrue(all(item["type"] == "text" for item in result["content"]))
            text = " ".join(item["text"] for item in result["content"])
            self.assertIn("Stopped " + app, text)
            self.assertIn(receipt["state"], text.lower())
            self.assertIn("Observe again", text)

    async def cancel_backlog(self):
        first, second = APPS[:2]
        self.call("held", "observe", first)
        held = (await self.barrier("observe", {first: {}}))[first]

        # Await an acknowledgement from the broker so these calls are actually
        # queued. ID 0 must cancel just like a nonzero integer or string.
        queued = [0, *range(100, 114)]
        for key in queued:
            self.call(key, "act", first, snapshot=SNAPSHOTS[first],
                      actions=[{"type": "press", "index": 1}])
        self.send("ping", "enqueued")
        self.assertEqual(await self.result("enqueued"), {})
        self.call("overflow", "observe", first)
        self.assertIn("Busy", (await self.result("overflow"))["content"][0]["text"])
        self.call("other", "observe", second)
        other = (await self.barrier("observe", {second: {}}))[second]
        await self.release(other, "other", "Second independent even under load")
        for key in queued:
            self.send("notifications/cancelled", requestId=key, reason="fixture")
        self.send("ping", "drained")
        self.assertEqual(await self.result("drained"), {})
        self.call("resume", "observe", first)
        self.call("independent", "observe", second)
        next_read = (await self.barrier("observe", {second: {}}))[second]
        await self.release(next_read, "independent", "Second still available")
        await self.release(held, "held", "First complete")
        resumed = (await self.barrier("observe", {first: {}}))[first]
        await self.release(resumed, "resume", "First available again")

    async def exercise(self):
        first, second, third, fourth = APPS
        for app in APPS:
            self.call("read-" + app, "observe", app)
        reads = await self.barrier("observe", {app: {} for app in APPS})
        for app in reversed(APPS):
            await self.release(reads[app], "read-" + app, "Snapshot " + SNAPSHOTS[app])

        actions = {}
        for i, app in enumerate(APPS, 1):
            actions[app] = {"snapshot": SNAPSHOTS[app],
                            "actions": [{"type": "set", "index": i, "value": "only " + app}]}
            self.call("write-" + app, "act", app, **actions[app])
        writes = await self.barrier("act", actions)

        # Hold the first app busy. Cancel its queued write and put an observe
        # behind it so a missed cancellation is visible on the very next request.
        self.call("drop", "act", first, snapshot=SNAPSHOTS[first],
                  actions=[{"type": "set", "index": 1, "value": "must never run"}])
        self.send("notifications/cancelled", requestId="drop", reason="fixture")
        self.call("next", "observe", first)
        self.send("ping", "sync")
        self.assertEqual(await self.result("sync"), {})
        for app in (third, fourth, second, first):
            await self.release(writes[app], "write-" + app, "Result " + app, ok=app != third)
        followup = await self.barrier("observe", {first: {}})
        await self.release(followup[first], "next", "Fresh " + first)

        self.call("unknown", "observe", "5 Missing")
        self.assertTrue((await self.result("unknown"))["isError"])
        self.call("override", "observe", first, workspace=WORKSPACES[second])
        self.assertTrue((await self.result("override"))["isError"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--bundle", action="store_true",
                        help="Use the two existing helpers in Build/Cloudy.app/Contents/Resources.")
    WindowGroupTests.bundle = parser.parse_args().bundle
    unittest.main(argv=[parser.prog])
