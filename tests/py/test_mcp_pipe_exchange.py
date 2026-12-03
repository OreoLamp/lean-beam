# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check pipe framing and notification/reply exchange through McpClient."""

import json
import os
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from types import SimpleNamespace

import pytest
from beam_test import mcp_client, pipe_lines

pytestmark = pytest.mark.unit


def _wire(message):
    return json.dumps(message, separators=(",", ":")).encode() + b"\n"


def test_notification_and_reply_in_one_write_are_demultiplexed(mcp_child):
    notification = {"jsonrpc": "2.0", "method": "notifications/message", "params": {"data": "ready"}}
    action = (
        "request = json.loads(sys.stdin.readline()); "
        f"os.write(1, {_wire(notification)!r} + "
        "json.dumps({'jsonrpc':'2.0','id':request['id'],'result':'reply'}, "
        "separators=(',', ':')).encode() + b'\\n'); "
        "sys.stdin.read()"
    )
    with mcp_child(action) as client:
        assert client.request("fixture")["result"] == "reply"
        assert client.notifications == [notification]
        client.finish()


def test_unexpected_reply_id_fails_the_waiting_request(mcp_child):
    wrong_reply = _wire({"jsonrpc": "2.0", "id": 3, "result": "wrong"})
    action = f"sys.stdin.readline(); os.write(1, {wrong_reply!r}); sys.stdin.read()"
    with mcp_child(action) as client, pytest.raises(RuntimeError, match="response for unknown request id 3"):
        client.request("fixture")


@pytest.mark.skipif(os.name != "posix", reason="manual deadline reads use POSIX pipe readiness")
def test_partial_response_timeout_leaves_the_frame_for_completion(mcp_child, monkeypatch):
    receipt = ("partial frame ready", None)
    action = (
        "request = json.loads(sys.stdin.readline()); "
        "frame = json.dumps({'jsonrpc':'2.0','id':request['id'],'result':'reply'}, "
        "separators=(',', ':')).encode() + b'\\n'; "
        "os.write(1, frame[:8]); "
        "os.write(2, b'fixture partial frame ready\\n'); "
        "json.loads(sys.stdin.readline()); "
        "os.write(1, frame[8:]); sys.stdin.read()"
    )
    with mcp_child(
        action,
        server_trace=True,
        stderr_receipt=lambda line: receipt if line == "fixture partial frame ready" else None,
        drain_stdout=False,
    ) as client:
        request = client.send_request("fixture")
        client.wait_for(
            lambda: client.has_stderr_receipt(receipt),
            deadline=time.monotonic() + 3,
            label="fixture partial-frame gate",
        )
        now = 0.0
        clock = SimpleNamespace(monotonic=lambda: now)
        read = pipe_lines.os.read

        def expire_after_read(fd, size):
            nonlocal now
            data = read(fd, size)
            if fd == client.proc.stdout.fileno():
                assert data == b'{"jsonrp'
                now = 2.0
            return data

        with monkeypatch.context() as patch:
            patch.setattr(mcp_client, "time", clock)
            patch.setattr(pipe_lines, "time", clock)
            patch.setattr(pipe_lines, "os", SimpleNamespace(read=expire_after_read))
            with pytest.raises(RuntimeError, match=f"timed out waiting for MCP response id {request}"):
                client.read_response(request, timeout=1)
        client.notify("fixture/continue")
        assert client.read_response(request)["result"] == "reply"
        client.finish()


def test_notifications_do_not_restart_the_response_deadline(mcp_child, monkeypatch):
    action = (
        "json.loads(sys.stdin.readline()); "
        "json.loads(sys.stdin.readline()); "
        "print(json.dumps({'jsonrpc':'2.0','method':'notifications/message',"
        "'params':{'data':'tick'}}), flush=True); "
        "sys.stdin.read()"
    )
    now = 0.0
    reader = None
    monkeypatch.setattr(mcp_client, "time", SimpleNamespace(monotonic=lambda: now))
    with ThreadPoolExecutor(max_workers=1) as executor, mcp_child(action) as client:
        request = client.send_request("fixture")
        waiting = threading.Event()
        condition_wait = client._state_changed.wait
        observe = client._observe_stdout_line

        def read_response():
            nonlocal reader
            reader = threading.current_thread()
            return client.read_response(request, timeout=5)

        def wait_until_notified(timeout=None):
            if threading.current_thread() is reader:
                waiting.set()
            return condition_wait(timeout)

        def observe_after_deadline(line):
            nonlocal now
            with client._state_changed:
                now = 6.0
                observe(line)

        monkeypatch.setattr(client._state_changed, "wait", wait_until_notified)
        monkeypatch.setattr(client, "_observe_stdout_line", observe_after_deadline)
        response = executor.submit(read_response)
        assert waiting.wait(3), "response reader did not enter its condition wait"
        client.notify("fixture/tick")
        with pytest.raises(RuntimeError, match=f"timed out waiting for MCP response id {request}"):
            response.result(timeout=3)
        assert len(client.notifications) == 1
