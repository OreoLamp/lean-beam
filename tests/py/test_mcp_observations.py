# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Bounded observation and failure reporting over owned MCP fixture pipes."""

import os
from unittest.mock import Mock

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
    with mcp_child(
        f"sys.stdin.read(); os.write(2, {output!r})", server_trace=True, stderr_receipt=trace_phase
    ) as client:
        client.finish()
        assert receipt.decode().strip() not in client.stderr_lines
        wait_for_trace(client, "terminal response ready", "saved receipt", request_id="request-a")


# Beam/Mcp/Server.lean supplies the trace header. Beam/Mcp/StdioServer.lean
# supplies these phase bodies. The live blocked-stdout and workspace scenarios
# in test-mcp-stdio.py exercise the producer and parser together.
@pytest.mark.parametrize(
    ("line", "receipt"),
    [
        (
            "lean-beam-mcp trace 42: stdout write start kind=response id=request-a-b method=<none> chars=512",
            ("stdout write start", "request-a-b"),
        ),
        (
            "lean-beam-mcp trace 42: stdout write putStr done kind=response id=request-a-b method=<none>",
            ("stdout write putStr done", "request-a-b"),
        ),
        (
            "lean-beam-mcp trace 42: request execution started id=request-a-b",
            ("request execution started", "request-a-b"),
        ),
        ("lean-beam-mcp trace 42: terminal response ready id=request-a-b", ("terminal response ready", "request-a-b")),
        ("lean-beam-mcp trace 42: runtime close finished", ("runtime close finished", None)),
    ],
)
def test_trace_phase_matches_product_literals(line, receipt):
    assert trace_phase(line) == receipt


@pytest.mark.parametrize(
    ("phase", "request_id"),
    [
        ("terminal response ready", None),
        ("terminal response ready", 5),
        ("terminal response ready", "5"),
        ("terminal response ready", "a" * 128),
        ("runtime close finished", "request-a"),
        ("unknown phase", None),
    ],
)
def test_unobservable_trace_target_is_rejected_before_waiting(phase, request_id):
    client = Mock(server_trace=True, timeout=1)
    with pytest.raises(ValueError, match="trace"):
        wait_for_trace(client, phase, "receipt", request_id=request_id)
    client.wait_for.assert_not_called()


@pytest.mark.parametrize(
    "line",
    [
        "lean-beam-mcp trace 42: terminal response ready request-a",
        "lean-beam-mcp trace 42: request execution started id",
        "lean-beam-mcp trace 42: stdout write start kind=response id=request-a method=<none>",
        "lean-beam-mcp trace 42: stdout write putStr done kind=response id=request-a",
        "lean-beam-mcp trace 42: stdout write start workspace output",
        "lean-beam-mcp trace 42: stdout write putStr done workspace output chars=242",
        "lean-beam-mcp trace 42: runtime close finished extra",
    ],
)
def test_malformed_known_phase_names_the_line(line):
    with pytest.raises(ValueError, match="malformed MCP trace") as error:
        trace_phase(line)
    assert line in str(error.value)


def test_trace_parser_leaves_valid_uncorrelatable_lines_alone():
    assert trace_phase("lean-beam-mcp trace 42: terminal response ready id=5") is None
    assert (
        trace_phase(
            "lean-beam-mcp trace 42: stdout write start kind=method id=<none> method=notifications/message chars=512"
        )
        is None
    )
    # Beam/Mcp/StdioOutput.lean labels streamed Lake and worker output frames without a request.
    assert trace_phase("lean-beam-mcp trace 42: stdout write start workspace output chars=242") is None
    assert trace_phase("lean-beam-mcp trace 42: stdout write putStr done workspace output") is None


def test_report_keeps_the_oldest_request_after_many_completed_pings(mcp_child):
    with mcp_child("sys.stdin.readline()\nfor _ in range(100): reply()\nsys.stdin.read()") as client:
        stuck = client.send_request("stalled operation", request_id="stuck")
        for _ in range(100):
            client.request("ping")
        report = client.diagnostic_context().split("recent completed MCP requests (", 1)[0]
        assert "pending MCP requests (1 total, 0 omitted):" in report
        assert 'id "stuck": stalled operation' in report
        client.finish(unanswered=(stuck,))


def test_report_counts_omitted_outstanding_requests(mcp_child, monkeypatch):
    monkeypatch.setattr(mcp_client, "_DIAGNOSTIC_PENDING_COUNT", 2)
    with mcp_child("sys.stdin.read()") as client:
        outstanding = [client.send_request(method) for method in ("first", "second", "third")]
        report = client.diagnostic_context().split("recent completed MCP requests (", 1)[0].splitlines()
        assert report[-3] == "pending MCP requests (3 total, 1 omitted):"
        assert report[-2].startswith("  id 1: first ")
        assert report[-1].startswith("  id 2: second ")
        client.finish(unanswered=outstanding)


def test_diagnostics_count_each_bounded_tail_after_eviction(mcp_child):
    stderr = b"first stderr record\n" + b"later trace record\n" * 80
    action = f"for _ in range(21): reply()\nsys.stdin.read(); os.write(2, {stderr!r})"
    with mcp_child(action, server_trace=True) as client:
        for index in range(21):
            client.request(f"ping-{index}")
        for _ in range(40):
            client.notify("fixture/tick")
        client.finish()
        report = client.diagnostic_context()
        assert "recent completed MCP requests (21 total, 1 omitted):" in report
        assert "MCP event timeline (last notification: <none>) (83 total, 3 omitted):" in report
        assert "lean-beam-mcp stderr tail (81 total, 1 omitted):" in report
        assert "first stderr record" not in report


def test_trace_only_stderr_rejects_an_evicted_violation(mcp_child):
    stderr = b"first non-trace record\nsecond non-trace record\n" + b"lean-beam-mcp trace 42: event\n" * 100
    with mcp_child(
        f"sys.stdin.read(); os.write(2, {stderr!r})", server_trace=True, trace_only_stderr=True, drain_stdout=False
    ) as client:
        client.proc.stdout.close()
        with pytest.raises(RuntimeError, match=r"unexpected non-trace stderr.*first non-trace record"):
            client.finish(stdout_closed=True)
        assert "first non-trace record" not in client.stderr_lines


@pytest.mark.parametrize(
    ("evidence", "reason"),
    [
        (b"lean-beam-mcp trace 42: terminal response ready request-a\n", "malformed MCP trace"),
        (
            b"lean-beam-mcp trace 42: terminal response ready id=request-a\n"
            b"lean-beam-mcp trace 43: terminal response ready id=request-b\n",
            "phase receipt limit exceeded",
        ),
    ],
)
def test_stderr_receipt_failure_leaves_the_pipe_draining(mcp_child, tmp_path, monkeypatch, evidence, reason):
    monkeypatch.setattr(mcp_client, "_STDERR_RECEIPT_COUNT", 1)
    action = (
        f"sys.stdin.read(); os.write(2, {evidence!r}); "
        "os.write(2, b'x' * (256 * 1024) + b'\\n'); Path('drained').touch()"
    )
    with mcp_child(action, server_trace=True, stderr_receipt=trace_phase) as client:
        with pytest.raises(RuntimeError, match=f"failed reading lean-beam-mcp stderr: .*{reason}"):
            client.finish()
        assert (tmp_path / "drained").is_file()


@pytest.mark.parametrize(
    ("fd", "limit", "stream"), [(1, "_STDOUT_FRAME_BYTES", "stdout"), (2, "_STDERR_LINE_BYTES", "stderr")]
)
def test_oversized_unterminated_record_fails_before_eof(mcp_child, monkeypatch, fd, limit, stream):
    monkeypatch.setattr(mcp_client, limit, 64)
    with (
        mcp_child(f"sys.stdin.readline(); os.write({fd}, b'x' * 65); sys.stdin.read()") as client,
        pytest.raises(RuntimeError, match=f"failed reading lean-beam-mcp {stream}: pipe line exceeds 64 bytes"),
    ):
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
