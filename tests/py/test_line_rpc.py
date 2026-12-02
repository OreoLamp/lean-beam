# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Line-delimited request framing and deadlines against owned fake children, without Lean."""

from contextlib import contextmanager
import json
import os
import subprocess
import sys
import time
from types import SimpleNamespace

import pytest

from beam_test import line_rpc, pipe_lines
from beam_test.cleanup import cleanup_on_exit
from beam_test.line_rpc import LineRpcClient, LineRpcError
from beam_test.pipe_lines import PipeLineReader
from beam_test.test_env import startup_environment

pytestmark = [
    pytest.mark.unit,
    pytest.mark.skipif(os.name != "posix", reason="deadline reads use POSIX pipe readiness"),
]

REQUEST = {"jsonrpc": "2.0", "id": 9, "method": "fixture"}
RESPONSE = {"jsonrpc": "2.0", "id": 9, "result": {"text": "λ"}}
NOTIFICATION = {"jsonrpc": "2.0", "method": "notifications/message", "params": {}}


def packet(*messages):
    return b"".join(json.dumps(message, ensure_ascii=False).encode() + b"\n"
                    for message in messages)


@contextmanager
def fake_server(action):
    """Run `action` after the child reads one request line, then hold stdout open until EOF."""
    source = (
        "import json, os, sys\n"
        "os.write(2, b'fixture ready\\n')\n"
        "request = json.loads(sys.stdin.buffer.readline())\n"
        + action + "\n"
        "sys.stdin.buffer.read()\n"
        "os._exit(0)\n"
    )
    proc = subprocess.Popen(
        [sys.executable, "-u", "-c", source],
        env=startup_environment(),
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        bufsize=0,
    )

    def settle():
        with proc.stdout, proc.stderr:
            try:
                proc.stdin.close()
                code = proc.wait(timeout=5)
            except (OSError, subprocess.TimeoutExpired):
                proc.kill()
                proc.wait(timeout=5)
                raise
            if code != 0:
                raise RuntimeError(f"fake child exited with {code}")

    with cleanup_on_exit(settle):
        ready = PipeLineReader(proc.stderr).read_line(deadline=time.monotonic() + 5)
        assert ready == b"fixture ready\n", f"fake child was not ready: {ready!r}"
        yield LineRpcClient(proc.stdin, proc.stdout, timeout_seconds=5)


def test_skips_coalesced_notification_before_reply():
    with fake_server(f"os.write(1, {packet(NOTIFICATION, RESPONSE)!r})") as client:
        response = client.request(REQUEST)
        assert response == RESPONSE


def test_skips_replies_without_an_exact_id_match():
    other_value = dict(RESPONSE, id=8, result="wrong value")
    other_type = dict(RESPONSE, id=9.0, result="wrong type")
    with fake_server(f"os.write(1, {packet(other_value, other_type, RESPONSE)!r})") as client:
        response = client.request(REQUEST)
        assert response["result"] == {"text": "λ"}


def test_notifications_do_not_reset_the_deadline(monkeypatch):
    with fake_server(f"os.write(1, {packet(NOTIFICATION, RESPONSE)!r})") as client:
        now = time.monotonic()
        read_line = client.lines.read_line

        def advance_after_notification(*, deadline):
            nonlocal now
            frame = read_line(deadline=deadline)
            now += 6
            return frame

        clock = SimpleNamespace(monotonic=lambda: now)
        monkeypatch.setattr(line_rpc, "time", clock)
        monkeypatch.setattr(pipe_lines, "time", clock)
        monkeypatch.setattr(client.lines, "read_line", advance_after_notification)
        with pytest.raises(LineRpcError, match="timed out"):
            client.request(REQUEST)


def test_full_input_pipe_uses_the_request_deadline(monkeypatch):
    # Fill an owned pipe with no consumer. Force its wait to expire without a real-time delay.
    read_fd, write_fd = os.pipe()
    with os.fdopen(read_fd, "rb") as reader, os.fdopen(write_fd, "wb", buffering=0) as writer:
        client = LineRpcClient(writer, reader, timeout_seconds=5)
        with pytest.raises(BlockingIOError):
            while True:
                os.write(write_fd, b"x" * 4096)

        select = line_rpc.select.select

        def check_full_pipe(readers, writers, errors, seconds):
            assert 0 < seconds <= 5
            return select(readers, writers, errors, 0)

        monkeypatch.setattr(line_rpc, "select", SimpleNamespace(select=check_full_pipe))
        with pytest.raises(LineRpcError, match="timed out writing JSON-RPC request"):
            client.request(REQUEST)


def test_fixture_exit_failure_preserves_the_primary_error():
    with pytest.raises(AssertionError, match="primary failure") as failure:
        with fake_server("sys.exit(7)") as client:
            with pytest.raises(LineRpcError, match="missing JSON-RPC response"):
                client.request(REQUEST)
            raise AssertionError("primary failure")
    assert failure.value.__notes__ == ["Cleanup also failed: fake child exited with 7"]


@pytest.mark.parametrize(("output", "error"), [
    (b"", "missing JSON-RPC response"),
    (b'{"jsonrpc":', "invalid JSON"),
    (b'{"id":9,"id":9,"result":0}\n', "invalid JSON"),
])
def test_eof_before_reply_fails(output, error):
    with fake_server(f"os.write(1, {output!r})\nos.close(1)") as client:
        with pytest.raises(LineRpcError, match=error):
            client.request(REQUEST)
