# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Bounded observation and failure reporting over owned MCP fixture pipes."""

import os

import pytest

from beam_test import mcp_client
from beam_test.mcp_scenarios import trace_phase, wait_for_status_log, wait_for_trace


pytestmark = pytest.mark.unit


@pytest.mark.parametrize("manual", [False, True])
def test_missing_status_fails_at_stdout_eof(mcp_child, manual):
    if manual and os.name != "posix":
        pytest.skip("manual reads use POSIX pipe readiness")
    with mcp_child("sys.stdin.read()", drain_stdout=not manual) as client:
        request = client.send_request("fixture")
        client.close_input()
        if manual:
            with pytest.raises(RuntimeError, match="closed stdout before response"):
                client.read_response(request)
        with pytest.raises(RuntimeError, match="closed stdout while waiting for"):
            wait_for_status_log(client, request, 1, "fixture status")


def test_phase_receipt_survives_stderr_tail_eviction(mcp_child):
    receipt = b"lean-beam-mcp trace 42: terminal response ready id=request-a\n"
    output = receipt + b"later trace\n" * 100
    with mcp_child(f"sys.stdin.read(); os.write(2, {output!r})",
                   server_trace=True, stderr_receipt=trace_phase) as client:
        client.finish()
        assert receipt.decode().strip() not in client.stderr_lines
        wait_for_trace(client, "terminal response ready", "saved receipt", request_id="request-a")


def test_phase_receipt_has_the_complete_writer_id():
    line = "lean-beam-mcp trace 42: stdout write start kind=response id=request-a-b method=<none> chars=512"
    assert trace_phase(line) == ("stdout write start", "request-a-b")


@pytest.mark.parametrize(("fd", "limit", "stream"), [
    (1, "_STDOUT_FRAME_BYTES", "stdout"),
    (2, "_STDERR_LINE_BYTES", "stderr"),
])
def test_oversized_unterminated_record_fails_before_eof(mcp_child, monkeypatch, fd, limit, stream):
    monkeypatch.setattr(mcp_client, limit, 64)
    with mcp_child(f"sys.stdin.readline(); os.write({fd}, b'x' * 65); sys.stdin.read()") as client:
        with pytest.raises(RuntimeError, match=f"failed reading lean-beam-mcp {stream}: pipe line exceeds 64 bytes"):
            client.request("fixture")


@pytest.mark.parametrize("limit", ["_NOTIFICATION_COUNT", "_NOTIFICATION_BYTES"])
def test_notification_overflow_fails_without_losing_evidence(mcp_child, monkeypatch, limit):
    notice = b'{"jsonrpc":"2.0","method":"fixture/notice"}\n'
    monkeypatch.setattr(mcp_client, limit, 1 if limit == "_NOTIFICATION_COUNT" else len(notice))
    with mcp_child(f"sys.stdin.read(); os.write(1, {notice * 2!r})") as client:
        with pytest.raises(RuntimeError, match="MCP notification retention limit exceeded"):
            client.finish()
        assert len(client.notifications) == 1


def test_rendering_request_timeout_leaves_the_reader_lock_free(mcp_child, monkeypatch):
    with mcp_child("sys.stdin.read()") as client:
        request = client.send_request("fixture")
        report = client.diagnostic_context

        def verify_lock_and_render():
            assert not client._state_changed._is_owned()
            return report()

        monkeypatch.setattr(client, "diagnostic_context", verify_lock_and_render)
        with pytest.raises(RuntimeError, match="timed out waiting for MCP response"):
            client.read_response(request, timeout=0)
