# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import sys
import tempfile
from unittest.mock import Mock

import pytest

from beam_test import mcp_client
from beam_test.mcp_scenarios import initialize, launch_mcp_client


pytestmark = pytest.mark.unit

TRACE_VARIABLES = (
    "LEAN_BEAM_MCP_TRACE",
    "LEAN_BEAM_BROKER_TRACE",
    "LEAN_BEAM_BROKER_WAIT_DIAGNOSTICS_WATCHDOG_MS",
)


def test_failed_negotiation_disposes_the_launched_client(tmp_path):
    child = """
import json, sys
request = json.loads(sys.stdin.readline())
print(json.dumps({"jsonrpc": "2.0", "id": request["id"],
                  "result": {"protocolVersion": "1900-01-01"}}), flush=True)
sys.stdin.read()
"""
    client = launch_mcp_client([sys.executable, "-c", child], cwd=tmp_path, timeout=3)
    with pytest.raises(RuntimeError, match="negotiated unexpected protocol version.*1900-01-01"):
        with client:
            initialize(client)
    assert client.proc.returncode == 0


@pytest.mark.parametrize(("server_trace", "expected"), [
    (False, [None, None, None]),
    (True, ["1", "1", "1234"]),
])
def test_explicit_mcp_trace_settings_reach_the_child(tmp_path, monkeypatch, server_trace, expected):
    monkeypatch.setenv("BEAM_MCP_STDIO_SERVER_TRACE", "1")
    monkeypatch.setenv("BEAM_MCP_STDIO_WAIT_DIAGNOSTICS_WATCHDOG_MS", "9999")
    for key in TRACE_VARIABLES:
        monkeypatch.setenv(key, "9999")

    script = (
        "import json, os, sys\n"
        "request = json.loads(sys.stdin.readline())\n"
        "values = [os.getenv(key) for key in sys.argv[1:]]\n"
        "print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': values}), flush=True)\n"
        "sys.stdin.read()\n"
    )
    client = launch_mcp_client(
        [sys.executable, "-c", script, *TRACE_VARIABLES],
        cwd=tmp_path, timeout=5, server_trace=server_trace, diagnostics_watchdog_ms="1234",
    )
    with client:
        assert client.request("read_trace_settings")["result"] == expected
        client.finish()


@pytest.mark.parametrize("variable", TRACE_VARIABLES)
def test_trace_off_rejects_explicit_trace_overrides(tmp_path, monkeypatch, variable):
    spawn = Mock(side_effect=AssertionError("conflicting launch reached Popen"))
    monkeypatch.setattr(mcp_client.subprocess, "Popen", spawn)

    with pytest.raises(ValueError, match=rf"server_trace=False conflicts with extra_env keys: {variable}"):
        launch_mcp_client(
            [sys.executable, "-c", "pass"], cwd=tmp_path, timeout=5,
            server_trace=False, extra_env={variable: "1"},
        )


@pytest.mark.parametrize(("server_trace", "watchdog"), [(False, "<unset>"), (True, "1234")])
def test_report_uses_effective_trace_settings(tmp_path, monkeypatch, server_trace, watchdog):
    monkeypatch.setenv("BEAM_MCP_STDIO_SERVER_TRACE", "1")
    monkeypatch.setenv("BEAM_MCP_STDIO_WAIT_DIAGNOSTICS_WATCHDOG_MS", "9999")
    with launch_mcp_client(
        [sys.executable, "-c", "import sys; sys.stdin.read()"],
        cwd=tmp_path, timeout=5, server_trace=server_trace, diagnostics_watchdog_ms="1234",
    ) as client:
        report = client.diagnostic_context().splitlines()
        assert f"server_trace: {server_trace}" in report
        assert f"diagnostics watchdog (ms): {watchdog}" in report
        client.finish()


@pytest.mark.parametrize(("executable", "options", "error"), [
    (sys.executable, {"shutdown_timout": 1}, TypeError),
    ("./missing-test-executable", {}, FileNotFoundError),
])
def test_failed_launch_removes_owned_environment(tmp_path, monkeypatch, executable, options, error):
    monkeypatch.setenv("TMPDIR", str(tmp_path))
    monkeypatch.setattr(tempfile, "tempdir", None)
    with pytest.raises(error) as failure:
        launch_mcp_client([executable, "-c", "pass"], cwd=tmp_path, timeout=5, **options)
    assert not list(tmp_path.iterdir())
    assert not getattr(failure.value, "__notes__", [])
