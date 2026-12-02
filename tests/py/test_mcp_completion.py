# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Exercise MCP completion and disposal with owned fake children."""

import subprocess
import sys
import threading
import time
from unittest.mock import Mock

import pytest

from beam_test.cleanup import cleanup_on_exit
from beam_test.mcp_client import McpClient
from beam_test.test_env import startup_environment


pytestmark = pytest.mark.unit

PRELUDE = """
import json, os, subprocess, sys, time
from pathlib import Path

def reply():
    request = json.loads(sys.stdin.readline())
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": "reply"}), flush=True)
"""


@pytest.fixture
def spawn(tmp_path):
    def start(action, *, timeout=3, **options):
        return McpClient(
            [sys.executable, "-c", PRELUDE + action], cwd=tmp_path, env=startup_environment(),
            timeout=timeout, **options,
        )
    return start


def wait_for_marker(path):
    deadline = time.monotonic() + 3
    while not path.exists():
        if time.monotonic() >= deadline:
            pytest.fail(f"fixture did not reach phase {path.name}")
        time.sleep(0.005)


@pytest.mark.parametrize(("tail", "failure"), [
    (b'{"jsonrpc":"2.0","id":1,"result":"duplicate"}\n', "response for unknown request id 1"),
    (b'not JSON\n', "stdout line is not valid JSON"),
    (b'{"jsonrpc":"2.0","id":"server","method":"forbidden"}\n', "forbidden server request"),
])
def test_finish_checks_stdout_after_the_last_reply(spawn, tail, failure):
    with spawn(f"reply(); sys.stdin.read(); os.write(1, {tail!r})") as client:
        assert client.request("fixture")["result"] == "reply"
        with pytest.raises(RuntimeError, match=failure):
            client.finish()


def test_finish_checks_exit_status_after_a_valid_reply(spawn):
    with spawn("reply(); sys.stdin.read(); sys.exit(7)") as client:
        assert client.request("fixture")["result"] == "reply"
        with pytest.raises(RuntimeError, match="exited with code 7, expected 0"):
            client.finish()


def test_finish_accepts_an_explicit_nonzero_exit(spawn):
    with spawn("sys.stdin.read(); sys.exit(7)") as client:
        client.finish(expected_exit=7)


def test_read_response_can_wait_for_a_buffered_reply_after_exit(spawn, monkeypatch):
    with spawn("reply(); sys.stdin.read()", drain_stdout=False) as client:
        request = client.send_request("fixture")
        client.close_input()
        assert client.proc.wait(timeout=3) == 0

        release = threading.Event()
        observe = client._observe_stdout_line
        wait = client.state_changed.wait

        def delayed_observation(line):
            assert release.wait(3)
            observe(line)

        def wait_for_response(timeout):
            release.set()
            return wait(timeout)

        with cleanup_on_exit(release.set):
            monkeypatch.setattr(client, "_observe_stdout_line", delayed_observation)
            monkeypatch.setattr(client.state_changed, "wait", wait_for_response)
            client.start_stdout_reader()
            assert client.read_response(request)["result"] == "reply"
        client.finish()


@pytest.mark.parametrize("reply_first", [False, True])
def test_known_reader_error_takes_precedence_over_a_deadline_or_reply(spawn, reply_first):
    invalid = b"not JSON\n"
    action = ("reply()" if reply_first else "sys.stdin.readline()") + f"; os.write(1, {invalid!r})"
    with spawn(action) as client:
        request = client.send_request("fixture")
        client.stdout_thread.join(timeout=3)
        assert not client.stdout_thread.is_alive(), "fixture stdout did not settle"
        with pytest.raises(RuntimeError, match="stdout line is not valid JSON"):
            client.read_response(request, timeout=0)


@pytest.mark.parametrize(("data", "trace", "failure"), [
    (b"\xff\n", True, "failed reading lean-beam-mcp stderr"),
    (b" \n", False, "wrote unexpected stderr"),
    (b"\n", False, "wrote unexpected stderr"),
])
def test_finish_checks_stderr_health_and_quietness_separately(spawn, data, trace, failure):
    with spawn(f"sys.stdin.read(); os.write(2, {data!r})", server_trace=trace) as client:
        with pytest.raises(RuntimeError, match=failure):
            client.finish()


def test_finish_requires_declared_unanswered_requests(spawn):
    with spawn("sys.stdin.read()") as client:
        request = client.send_request("fixture")
        with pytest.raises(RuntimeError, match="requests still pending at finish"):
            client.finish()
        client.finish(unanswered=(request,))


def test_finish_reports_an_inherited_pipe_and_disposal_preserves_environment(spawn, tmp_path):
    descendant = """
from pathlib import Path
import time
Path("entered").touch()
deadline = time.monotonic() + 4
while not Path("release").exists() and time.monotonic() < deadline:
    time.sleep(0.005)
"""
    cleanup = Mock()
    client = spawn(
        f"subprocess.Popen([sys.executable, '-c', {descendant!r}], "
        "stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL); sys.stdin.read()",
        shutdown_timeout=0.05, cleanup_environment=cleanup,
    )
    disposal_started = False
    try:
        wait_for_marker(tmp_path / "entered")
        client.close_input(timeout=3)
        assert client.proc.wait(timeout=3) == 0
        with pytest.raises(RuntimeError, match="pipe workers did not settle after exit: stdout"):
            client.finish()
        disposal_started = True
        with pytest.raises(RuntimeError, match="cleanup unconfirmed.*stdout") as failure:
            client.close()
    finally:
        (tmp_path / "release").touch()
        if not disposal_started:
            client.close()
        client.stdout_thread.join(timeout=3)
    assert not client.stdout_thread.is_alive()
    with pytest.raises(RuntimeError) as repeated:
        client.close()
    assert repeated.value is failure.value
    cleanup.assert_not_called()


def test_disposal_releases_a_blocked_send(spawn, tmp_path):
    action = "sys.stdin.buffer.read(1); Path('blocked').touch(); time.sleep(4)"
    with spawn(action, timeout=3, shutdown_timeout=1) as client:
        failures = []

        def send():
            try:
                client.send_raw(b"x" * (4 * 1024 * 1024))
            except RuntimeError as error:
                failures.append(str(error))

        writer = threading.Thread(target=send, daemon=True)
        writer.start()
        wait_for_marker(tmp_path / "blocked")
        with pytest.raises(RuntimeError, match="timed out closing MCP stdin"):
            client.close_input(timeout=0)
        client.close()
        writer.join(timeout=1)
        assert not writer.is_alive()
        assert len(failures) == 1 and "delivery is unconfirmed" in failures[0]


def test_blocked_send_has_a_deadline(spawn, tmp_path):
    with spawn("Path('idle').touch(); time.sleep(4)", timeout=0.05, shutdown_timeout=1) as client:
        wait_for_marker(tmp_path / "idle")
        with pytest.raises(RuntimeError, match="timed out writing MCP stdin; delivery is unconfirmed"):
            client.send_raw(b"x" * (4 * 1024 * 1024))


def test_reader_start_failure_disposes_the_child_before_the_environment(spawn, monkeypatch):
    popen = Mock(wraps=subprocess.Popen)
    children = []

    def record_spawn(*args, **kwargs):
        child = popen(*args, **kwargs)
        children.append(child)
        return child

    monkeypatch.setattr(subprocess, "Popen", record_spawn)
    start = threading.Thread.start
    starts = 0

    def fail_stderr(thread):
        nonlocal starts
        starts += 1
        if starts == 3:
            raise RuntimeError("injected stderr startup failure")
        start(thread)

    def cleanup():
        child, = children
        assert child.returncode is not None
        assert child.stdin.closed and child.stdout.closed and child.stderr.closed

    monkeypatch.setattr(threading.Thread, "start", fail_stderr)
    callback = Mock(side_effect=cleanup)
    with pytest.raises(RuntimeError, match="injected stderr startup failure") as failure:
        spawn("sys.stdin.read()", cleanup_environment=callback)
    callback.assert_called_once_with()
    assert not getattr(failure.value, "__notes__", [])


def test_disposal_failure_annotates_the_primary_error(spawn):
    cleanup = Mock(side_effect=OSError("could not remove fixture environment"))
    with pytest.raises(AssertionError, match="scenario failed") as failure:
        with spawn("sys.stdin.read()", cleanup_environment=cleanup):
            raise AssertionError("scenario failed")
    assert failure.value.__notes__ == ["Cleanup also failed: could not remove fixture environment"]
