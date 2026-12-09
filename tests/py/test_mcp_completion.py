# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Exercise MCP completion and disposal with owned fake children."""

import os
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from types import SimpleNamespace
from unittest.mock import Mock

import pytest
from beam_test import mcp_client
from beam_test.cleanup import cleanup_on_exit

pytestmark = pytest.mark.unit


def wait_for_marker(path):
    deadline = time.monotonic() + 3
    while not path.exists():
        if time.monotonic() >= deadline:
            pytest.fail(f"fixture did not reach phase {path.name}")
        time.sleep(0.005)


@pytest.mark.parametrize(
    ("tail", "failure"),
    [
        (b'{"jsonrpc":"2.0","id":1,"result":"duplicate"}\n', "duplicate response id 1"),
        (b"not JSON\n", "stdout line is not valid JSON"),
        (b'{"jsonrpc":"2.0","id":"server","method":"forbidden"}\n', "forbidden server request"),
    ],
)
def test_finish_checks_stdout_after_the_last_reply(mcp_child, tail, failure):
    with mcp_child(f"reply(); sys.stdin.read(); os.write(1, {tail!r})") as client:
        assert client.request("fixture")["result"] == "reply"
        with pytest.raises(RuntimeError, match=failure):
            client.finish()


def test_finish_checks_exit_status_after_a_valid_reply(mcp_child):
    action = (
        "reply(); sys.stdin.read(); os.write(2, b'lean-beam-mcp trace 42: fixture shutdown failure\\n'); sys.exit(7)"
    )
    with mcp_child(action, server_trace=True) as client:
        assert client.request("fixture")["result"] == "reply"
        with pytest.raises(RuntimeError, match="exited with code 7, expected 0") as failure:
            client.finish()
        assert "fixture shutdown failure" in str(failure.value)


def test_finish_accepts_an_explicit_nonzero_exit(mcp_child):
    with mcp_child("sys.stdin.read(); sys.exit(7)") as client:
        client.finish(expected_exit=7)


def test_finish_reports_crash_with_an_outstanding_request(mcp_child):
    with mcp_child("sys.stdin.readline(); sys.exit(7)") as client:
        client.send_request("interrupted operation", request_id="crashed")
        with pytest.raises(RuntimeError, match="exited with code 7, expected 0") as failure:
            client.finish()
        assert 'id "crashed": interrupted operation' in str(failure.value)


def test_stalled_eof_requires_forced_disposal(mcp_child, tmp_path, monkeypatch):
    with mcp_child("reply(); sys.stdin.read(); Path('eof').touch(); time.sleep(20)") as client:
        assert client.request("fixture")["result"] == "reply"
        client.close_input()
        wait_for_marker(tmp_path / "eof")
        with pytest.raises(RuntimeError, match=r"waiting .* for lean-beam-mcp to exit after EOF"):
            client.finish(timeout=0)

        # Expire the first disposal wait on demand. The wait after kill must reap the child.
        wait = client.proc.wait

        def expire_grace_period(*, timeout):
            monkeypatch.setattr(client.proc, "wait", wait)
            return wait(timeout=0)

        monkeypatch.setattr(client.proc, "wait", expire_grace_period)
        client.close()
        assert client.proc.returncode not in (0, None)


def test_read_response_can_wait_for_a_buffered_reply_after_exit(mcp_child, monkeypatch):
    with mcp_child("reply(); sys.stdin.read()", drain_stdout=False) as client:
        request = client.send_request("fixture")
        client.close_input()
        assert client.proc.wait(timeout=3) == 0

        release = threading.Event()
        observe = client._observe_stdout_line
        wait = client._state_changed.wait

        def delayed_observation(line):
            assert release.wait(3)
            observe(line)

        def wait_for_response(timeout):
            release.set()
            return wait(timeout)

        with cleanup_on_exit(release.set):
            monkeypatch.setattr(client, "_observe_stdout_line", delayed_observation)
            monkeypatch.setattr(client._state_changed, "wait", wait_for_response)
            client.start_stdout_reader()
            assert client.read_response(request)["result"] == "reply"
        client.finish()


@pytest.mark.parametrize("reply_first", [False, True])
def test_known_reader_error_takes_precedence_over_a_deadline_or_reply(mcp_child, reply_first):
    invalid = b"not JSON\n"
    action = ("reply()" if reply_first else "sys.stdin.readline()") + f"; os.write(1, {invalid!r})"
    with mcp_child(action) as client:
        request = client.send_request("fixture")
        client.stdout_thread.join(timeout=3)
        assert not client.stdout_thread.is_alive(), "fixture stdout did not settle"
        with pytest.raises(RuntimeError, match="stdout line is not valid JSON"):
            client.read_response(request, timeout=0)


@pytest.mark.parametrize(
    ("data", "trace", "failure"),
    [
        (b"\xff\n", True, "failed reading lean-beam-mcp stderr"),
        (b" \n", False, "wrote unexpected stderr"),
        (b"\n", False, "wrote unexpected stderr"),
    ],
)
def test_finish_checks_stderr_health_and_quietness_separately(mcp_child, data, trace, failure):
    with (
        mcp_child(f"sys.stdin.read(); os.write(2, {data!r})", server_trace=trace) as client,
        pytest.raises(RuntimeError, match=failure),
    ):
        client.finish()


@pytest.mark.parametrize("trace", [False, True])
def test_finish_drains_large_stderr_before_applying_policy(mcp_child, trace):
    action = "sys.stdin.read(); os.write(2, b'x' * (256 * 1024) + b'\\n')"
    with mcp_child(action, server_trace=trace) as client:
        if trace:
            client.finish()
        else:
            with pytest.raises(RuntimeError, match="wrote unexpected stderr"):
                client.finish()


def test_finish_requires_declared_unanswered_requests(mcp_child):
    with mcp_child("sys.stdin.read()") as client:
        request = client.send_request("fixture")
        with pytest.raises(RuntimeError, match="requests still pending at finish"):
            client.finish()
        client.finish(unanswered=(request,))
        with pytest.raises(RuntimeError, match="intentionally unanswered"):
            client.read_response(request)


def test_finish_reports_an_inherited_pipe_and_disposal_preserves_environment(mcp_child, tmp_path, monkeypatch):
    descendant = """
import os
from pathlib import Path
import time
Path("descendant.pid").write_text(str(os.getpid()))
Path("entered").touch()
deadline = time.monotonic() + 4
while not Path("release").exists() and time.monotonic() < deadline:
    time.sleep(0.005)
"""
    cleanup = Mock()
    client = mcp_child(
        f"subprocess.Popen([sys.executable, '-c', {descendant!r}], "
        "stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL); sys.stdin.read()",
        take_environment_cleanup=lambda: cleanup,
    )
    disposal_started = False

    def release_descendant():
        (tmp_path / "release").touch()
        try:
            if not disposal_started:
                client.close()
        finally:
            client.stdout_thread.join(timeout=3)
            if sys.platform == "linux" and not client.stdout_thread.is_alive():
                # The unit runner adopts the descendant after its leader exits.
                if (pid_file := tmp_path / "descendant.pid").exists():
                    os.waitpid(int(pid_file.read_text()), 0)

    with cleanup_on_exit(release_descendant):
        wait_for_marker(tmp_path / "entered")
        client.close_input(timeout=3)
        assert client.proc.wait(timeout=3) == 0
        client.stderr_thread.join(timeout=3)
        assert not client.stderr_thread.is_alive()
        with pytest.raises(RuntimeError, match="pipe workers did not settle after exit: stdout"):
            client.finish(timeout=0)
        disposal_started = True
        monkeypatch.setattr(client, "shutdown_timeout", 0)
        with pytest.raises(RuntimeError, match=r"cleanup unconfirmed.*stdout") as failure:
            client.close()
    assert not client.stdout_thread.is_alive()
    with pytest.raises(RuntimeError) as repeated:
        client.close()
    assert repeated.value is failure.value
    cleanup.assert_not_called()


def test_disposal_releases_a_blocked_send(mcp_child, tmp_path):
    action = "sys.stdin.buffer.read(1); Path('blocked').touch(); time.sleep(4)"
    with mcp_child(action, timeout=3, shutdown_timeout=1) as client:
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


def test_disposal_releases_close_input_while_the_send_is_blocked(mcp_child, tmp_path, monkeypatch):
    action = "sys.stdin.buffer.read(1); Path('blocked').touch(); time.sleep(20)"
    with ThreadPoolExecutor(max_workers=2) as workers, mcp_child(action) as client:
        send = workers.submit(client.send_raw, b"x" * (4 * 1024 * 1024))
        wait_for_marker(tmp_path / "blocked")
        close_input = workers.submit(client.close_input)
        with client._state_changed:
            assert client._state_changed.wait_for(lambda: client._input_closing, timeout=1)
        assert not close_input.done(), "close_input did not wait for the pending write"
        kill = client.proc.kill

        def check_waiter_before_kill():
            try:
                with pytest.raises(RuntimeError, match="MCP client is being disposed"):
                    close_input.result(timeout=1)
            finally:
                kill()

        monkeypatch.setattr(client.proc, "kill", check_waiter_before_kill)
        client.close()
        with pytest.raises(RuntimeError, match="delivery is unconfirmed"):
            send.result(timeout=1)


def test_blocked_send_has_a_deadline(mcp_child, tmp_path, monkeypatch):
    action = "sys.stdin.buffer.read(1); Path('blocked').touch(); time.sleep(20)"
    now = 0.0
    monkeypatch.setattr(mcp_client, "time", SimpleNamespace(monotonic=lambda: now))
    with ThreadPoolExecutor(max_workers=1) as workers, mcp_child(action, timeout=1) as client:
        send = workers.submit(client.send_raw, b"x" * (4 * 1024 * 1024))
        wait_for_marker(tmp_path / "blocked")
        with client._state_changed:
            now = 2.0
            client._state_changed.notify_all()
        with pytest.raises(RuntimeError, match="timed out writing MCP stdin; delivery is unconfirmed"):
            send.result(timeout=2)


def test_reader_start_failure_disposes_the_child_before_the_environment(mcp_child, monkeypatch):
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
        (child,) = children
        assert child.returncode is not None
        assert child.stdin.closed and child.stdout.closed and child.stderr.closed

    monkeypatch.setattr(threading.Thread, "start", fail_stderr)
    callback = Mock(side_effect=cleanup)
    with pytest.raises(RuntimeError, match="injected stderr startup failure") as failure:
        mcp_child("sys.stdin.read()", take_environment_cleanup=lambda: callback)
    callback.assert_called_once_with()
    assert not getattr(failure.value, "__notes__", [])


def test_disposal_failure_annotates_the_primary_error(mcp_child):
    cleanup = Mock(side_effect=OSError("could not remove fixture environment"))
    with (
        pytest.raises(AssertionError, match="scenario failed") as failure,
        mcp_child("sys.stdin.read()", take_environment_cleanup=lambda: cleanup),
    ):
        raise AssertionError("scenario failed")
    assert failure.value.__notes__ == ["Cleanup also failed: could not remove fixture environment"]
