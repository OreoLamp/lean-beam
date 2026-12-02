# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Line-delimited request framing and deadlines against owned fake children, without Lean."""

import concurrent.futures
from contextlib import contextmanager
import itertools
import json
import os
import subprocess
import sys
import time
from unittest import mock

import pytest

from beam_test import line_rpc, pipe_lines
from beam_test.line_rpc import LineRpcClient, LineRpcError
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
def fake_server(action, *, timeout_seconds=5):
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
        text=True, encoding="utf-8",
    )
    try:
        # Establish setup separately from any intentionally short request deadline.
        ready = proc.stderr.readline()
        assert ready == "fixture ready\n", "fake child was not ready"
        yield proc, LineRpcClient(proc.stdin, proc.stdout, timeout_seconds)
    finally:
        proc.stdin.close()
        try:
            code = proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            raise
        finally:
            proc.stdout.close()
            proc.stderr.close()
        assert code == 0, f"fake child exited with {code}"


def release_tail(proc):
    proc.stdin.write("release tail\n")
    proc.stdin.flush()


def test_skips_coalesced_notification_before_reply():
    with fake_server(f"os.write(1, {packet(NOTIFICATION, RESPONSE)!r})") as (_, client):
        response = client.request(REQUEST)
        assert response == RESPONSE


def test_skips_replies_without_an_exact_id_match():
    other_value = dict(RESPONSE, id=8, result="wrong value")
    other_type = dict(RESPONSE, id=9.0, result="wrong type")
    with fake_server(f"os.write(1, {packet(other_value, other_type, RESPONSE)!r})") as (_, client):
        response = client.request(REQUEST)
        assert response["result"] == {"text": "λ"}


def test_notifications_do_not_reset_the_deadline():
    with fake_server(f"os.write(1, {packet(NOTIFICATION, RESPONSE)!r})") as (_, client):
        clock = mock.Mock()
        # Each clock read advances 2s against the 5s deadline, so time crosses it after the
        # notification is framed even though the reply is already buffered.
        clock.monotonic.side_effect = itertools.count(time.monotonic(), 2)
        with mock.patch.object(line_rpc, "time", clock), \
                mock.patch.object(pipe_lines, "time", clock):
            with pytest.raises(LineRpcError, match="timed out"):
                client.request(REQUEST)


def test_partial_line_respects_the_deadline():
    reply = packet(RESPONSE)
    action = (f"os.write(1, {reply[:5]!r})\n"
              "sys.stdin.buffer.readline()\n"
              f"os.write(1, {reply[5:]!r})")
    with fake_server(action, timeout_seconds=0.05) as (proc, client):
        with concurrent.futures.ThreadPoolExecutor(max_workers=1) as executor:
            pending = executor.submit(client.request, REQUEST)
            try:
                with pytest.raises(LineRpcError, match="timed out"):
                    pending.result(timeout=2)
            finally:
                release_tail(proc)


@pytest.mark.parametrize(("output", "error"), [
    (b"", "missing MCP response"),
    (b'{"jsonrpc":', "invalid JSON"),
    (b'{"id":9,"id":9,"result":0}\n', "invalid JSON"),
])
def test_eof_before_reply_fails(output, error):
    with fake_server(f"os.write(1, {output!r})\nos.close(1)") as (_, client):
        with pytest.raises(LineRpcError, match=error):
            client.request(REQUEST)
