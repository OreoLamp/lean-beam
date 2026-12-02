#!/usr/bin/env python3

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Exercise the installed MCP smoke reader with a real notification-producing pipe."""

from contextlib import contextmanager
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from lib.process_watchdog import run_with_watchdog
from beam_test.test_env import prepare_legacy_python


REPO = Path(__file__).resolve().parents[1]
SETUP_TIMEOUT = 5
SMOKE_WATCHDOG_TIMEOUT = 30
FIXTURE_LIFETIME = SMOKE_WATCHDOG_TIMEOUT + 5


SERVER = f"#!/usr/bin/env python3\nFIXTURE_LIFETIME = {FIXTURE_LIFETIME}\n" + '''
import json
import os
from pathlib import Path
import sys
import threading
import time

mode = os.environ["BEAM_MCP_READER_TEST_MODE"]
fixture_root = os.getcwd()

def stop_with_fixture():
    # Fallback after a failed fixture, never evidence that the client reaped this process.
    deadline = time.monotonic() + FIXTURE_LIFETIME
    while os.path.isdir(fixture_root) and time.monotonic() < deadline:
        time.sleep(0.02)
    os._exit(124)

threading.Thread(target=stop_with_fixture, daemon=True).start()
with open(os.environ["BEAM_MCP_READER_TEST_PID"], "a") as stream:
    stream.write(str(os.getpid()) + "\\n")

if mode == "early-exit":
    sys.stdin.readline()
    print("fixture discovery stderr", file=sys.stderr, flush=True)
    sys.exit(0)

def complete(result):
    result.update(resultType="complete", _meta={
        "io.modelcontextprotocol/serverInfo": {"name": "lean-beam-mcp"}})
    return result

for line in sys.stdin:
    request = json.loads(line)
    method = request.get("method")
    if method == "server/discover":
        assert request["params"]["_meta"]["io.modelcontextprotocol/protocolVersion"] == "2026-07-28"
        print(json.dumps({"jsonrpc": "2.0", "id": request["id"],
                          "result": complete({"supportedVersions": ["2026-07-28"]})}), flush=True)
    elif method == "initialize":
        assert request["params"]["protocolVersion"] == "2025-11-25"
        print(json.dumps({"jsonrpc": "2.0", "id": 1,
                          "result": {"protocolVersion": "2025-11-25",
                                     "capabilities": {"tools": {}, "logging": {}}}}), flush=True)
    elif method == "tools/call":
        arguments = request["params"]["arguments"]
        assert arguments["workspace"]["root"] == os.getcwd()
        if arguments["path"] == "__beam_mcp_smoke_missing__.lean":
            err_code = "workerExited" if mode == "missing-wrong-code" else "invalidParams"
            result = complete({
                "isError": mode != "missing-accepted",
                "content": [{"type": "text", "text": f"error: {err_code}\\nmessage: missing {arguments['path']}"}]})
            if mode == "missing-invalid-result-type":
                result["resultType"] = "incomplete"
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
            continue
        source = Path(arguments["path"])
        if source.parent.name.startswith("beam-input-smoke-"):
            assert source.exists() and source.name in ("notes.txt", "Directory.lean")
            reason = {"notes.txt": "not a .lean source file",
                      "Directory.lean": "not a regular source file"}[source.name]
            location = str(source)
            if mode == "unsupported-missing-reason":
                reason = "invalid"
            if mode == "unsupported-missing-path":
                location = "unknown"
            result = complete({"isError": True, "content": [{"type": "text", "text":
                f"error: invalidParams\\nmessage: {location} is {reason}"}]})
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
            continue
        assert arguments["path"] == "PositionEmptyLine.lean"
        notice = {"jsonrpc": "2.0", "method": "notifications/message",
                  "params": {"level": "notice", "logger": "beam.status",
                             "data": {"message": "lean_sync is still working."}}}
        lines = ["version: true" if mode == "boolean-version" else "v1", "save_ready: true"]
        if mode == "null-progress":
            lines.append("progress: null")
        elif mode == "invalid-progress":
            lines.append("progress: incomplete (updates=zero)")
        elif mode == "trailing-progress-junk":
            lines.append("progress: incomplete (updates=0) junk")
        elif mode == "in-progress":
            lines.append("progress: incomplete (updates=0)")
        response = {"jsonrpc": "2.0", "id": 2,
                    "result": complete({"isError": "false" if mode == "string-is-error" else False,
                        "content": [{"type": "text", "text": "\\n".join(lines)}]})}
        if mode == "invalid-result-type":
            response["result"]["resultType"] = "incomplete"
        sys.stdout.write(json.dumps(notice) + "\\n" + json.dumps(response) + "\\n")
        sys.stdout.flush()
'''


class InstalledMcpSmokeReaderTest(unittest.TestCase):
    @contextmanager
    def fake_server(self, mode):
        with tempfile.TemporaryDirectory(prefix="beam-mcp-reader-") as tmp:
            root = Path(tmp).resolve()
            server = root / "fake-mcp"
            server.write_text(SERVER)
            server.chmod(0o755)
            # Only the fixture's own settings: the MCP client applies them over the shared policy.
            overrides = {"BEAM_MCP_READER_TEST_MODE": mode,
                         "BEAM_MCP_READER_TEST_PID": str(root / "server.pid"),
                         "BEAM_MCP_SMOKE_TIMEOUT": str(SETUP_TIMEOUT)}
            yield server, root, overrides

    def run_smoke(self, mode, *options):
        with self.fake_server(mode) as (server, root, env):
            command = [sys.executable, str(REPO / "tests/lib/installed-mcp-smoke.py"), str(server), str(root),
                       *options]
            try:
                result = run_with_watchdog(command, env=dict(os.environ, **env),
                                           timeout=SMOKE_WATCHDOG_TIMEOUT)
            except subprocess.TimeoutExpired as error:
                self.fail(f"whole smoke fixture watchdog expired\n"
                          f"{error.output or ''}\n{error.stderr or ''}")
            pid_path = root / "server.pid"
            self.assertTrue(pid_path.exists(), result.stderr)
            pids = [int(line) for line in pid_path.read_text().splitlines()]
            result.child_alive = False
            for pid in pids:
                try:
                    os.kill(pid, 0)
                    result.child_alive = True
                except ProcessLookupError:
                    pass
            return result

    def assert_smoke_passes(self, mode):
        result = self.run_smoke(mode)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), {
            "ok": True, "progress": {
                family: {"updates": 0, "done": mode != "in-progress"}
                for family in ["modern", "legacy"]}})
        self.assertFalse(result.child_alive)

    def test_successful_sync_and_source_errors_complete_in_both_protocols(self):
        self.assert_smoke_passes("adapter-success")

    def test_valid_incomplete_progress(self):
        self.assert_smoke_passes("in-progress")

    def test_malformed_responses(self):
        for mode, message in [("string-is-error", "lean_sync expected isError=False"),
                              ("boolean-version", "lean_sync missing version payload"),
                              ("null-progress", "invalid progress header"),
                              ("invalid-progress", "invalid progress header"),
                              ("trailing-progress-junk", "invalid progress header"),
                              ("invalid-result-type", "missing resultType")]:
            with self.subTest(mode=mode):
                result = self.run_smoke(mode)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertFalse(result.child_alive)

    def test_missing_file_must_fail(self):
        result = self.run_smoke("missing-accepted")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing-file error expected isError=True", result.stderr)
        self.assertFalse(result.child_alive)

    def test_missing_file_error_contract(self):
        for mode, message in [("missing-wrong-code", "unexpected missing-file error code"),
                              ("missing-invalid-result-type", "missing resultType")]:
            with self.subTest(mode=mode):
                result = self.run_smoke(mode)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertFalse(result.child_alive)

    def test_unsupported_source_error_contract(self):
        for evidence in ("reason", "path"):
            with self.subTest(evidence=evidence):
                result = self.run_smoke(f"unsupported-missing-{evidence}")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"unsupported-source error omitted {evidence}", result.stderr)
                self.assertFalse(result.child_alive)

    def test_traced_adapter_reports_stderr_after_discovery_fails(self):
        result = self.run_smoke("early-exit", "--server-trace")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("closed stdout before response", result.stderr)
        self.assertIn("fixture discovery stderr", result.stderr)
        self.assertFalse(result.child_alive)


if __name__ == "__main__":
    prepare_legacy_python()
    unittest.main()
