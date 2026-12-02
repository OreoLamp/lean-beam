# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import sys

import pytest

from beam_test.mcp_scenarios import McpScenarioClient


pytestmark = pytest.mark.unit


@pytest.mark.parametrize(("server_trace", "expected"), [
    (False, [None, None, None]),
    (True, ["1", "1", "1234"]),
])
def test_explicit_mcp_trace_settings_reach_the_child(tmp_path, monkeypatch, server_trace, expected):
    child_keys = (
        "LEAN_BEAM_MCP_TRACE", "LEAN_BEAM_BROKER_TRACE",
        "LEAN_BEAM_BROKER_WAIT_DIAGNOSTICS_WATCHDOG_MS",
    )
    monkeypatch.setenv("BEAM_MCP_STDIO_SERVER_TRACE", "1")
    monkeypatch.setenv("BEAM_MCP_STDIO_WAIT_DIAGNOSTICS_WATCHDOG_MS", "9999")
    for key in child_keys:
        monkeypatch.setenv(key, "9999")

    script = (
        "import json, os, sys\n"
        "request = json.loads(sys.stdin.readline())\n"
        "values = [os.getenv(key) for key in sys.argv[1:]]\n"
        "print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': values}), flush=True)\n"
        "sys.stdin.read()\n"
    )
    client = McpScenarioClient(
        [sys.executable, "-c", script, *child_keys],
        cwd=tmp_path, timeout=5, server_trace=server_trace, diagnostics_watchdog_ms="1234",
    )
    try:
        assert client.request("read_trace_settings")["result"] == expected
    finally:
        client.close()
