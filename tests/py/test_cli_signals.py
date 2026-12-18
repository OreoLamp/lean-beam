# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""CLI signal dispositions, observed at the process boundary through `beam-cli-fixture`.

POSIX only: the cases send POSIX signals, and blocked-output detection reads pipe capacity.
Cases that need a broker run it as a parent-owned fake on loopback (`beam_test.cli_fixture`).
"""

import os
import signal
import socket
import subprocess
from contextlib import contextmanager

import pytest
from beam_test import REPO_ROOT
from beam_test.cli_fixture import EVENT_PAYLOADS, WAIT, fake_broker, read_line, reply_frame, save_receipt
from beam_test.json_wire import decode_json
from beam_test.pipe_lines import PipeLineReader
from beam_test.polling import wait_until

pytestmark = pytest.mark.on("posix")


def sig(name):
    """The POSIX signal named `INT`, `TERM` or `HUP`; looked up late so Windows can import the module."""
    return getattr(signal, "SIG" + name)


# --- interrupt watcher (InterruptWatcherTest.child) ---------------------------------------------


def run_watcher_mode(fixture_cli, mode, final_signal):
    """The child exits after its own cleanup, then raises the signal at itself, so death means restored."""
    result = fixture_cli.run("--interrupt-watcher", mode)
    assert result.stdout == b"watcher cleanup complete\n", result.stderr
    assert result.returncode == -final_signal, result.stderr


@pytest.mark.parametrize("mode", ["return", "throw-INT"])
def test_watcher_release_restores_sigint_default(fixture_cli, mode):
    run_watcher_mode(fixture_cli, mode, signal.SIGINT)


@pytest.mark.parametrize("name", ["TERM", "HUP"])
def test_watcher_throw_restores_other_owner_signal(fixture_cli, name):
    run_watcher_mode(fixture_cli, "throw-" + name, sig(name))


@pytest.mark.parametrize("name", ["INT", "TERM", "HUP"])
def test_watcher_delivery_and_later_watcher_are_isolated(fixture_cli, name):
    run_watcher_mode(fixture_cli, "signal-" + name, sig(name))


@pytest.mark.parametrize("name", ["INT", "TERM", "HUP"])
def test_repeated_signals_leave_owner_scope_alive(fixture_cli, name):
    with fixture_cli.spawn("--interrupt-watcher", "owner-held") as child:
        lines = PipeLineReader(child.stdout)
        assert read_line(lines, "owner watcher ready") == b"owner watcher ready\n"
        child.send_signal(sig(name))
        assert read_line(lines, "owner stop latch") == b"owner stop latched\n"
        child.send_signal(sig(name))
        # A survival check, not an acknowledgement of delivery: the scope stays open until the
        # fixture is killed, so no signal can race teardown.
        with pytest.raises(subprocess.TimeoutExpired):
            child.wait(timeout=0.2)


def test_cancellation_during_owner_acquisition_fails_before_readiness(fixture_cli, products, loopback):
    # The child starts a real daemon fixture and plugin from the checkout build tree, located from its cwd.
    products("beam-daemon-fixture")
    result = fixture_cli.run("--interrupt-watcher", "owner-acquisition", cwd=REPO_ROOT, timeout=30)
    assert result.returncode == 130, result.stderr
    assert decode_json(result.stdout)["error"]["code"] == "requestCancelled"
    assert b"Beam request interrupted" in result.stderr


def test_initial_progress_has_an_active_interrupt_watcher(fixture_cli, execution_env, loopback):
    # Gate the progress rendering boundary so the signal cannot miss the startup window. The listener
    # never accepts: any connection racing the signal stays pending until cancellation.
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        port = str(listener.getsockname()[1])
        with fixture_cli.spawn(
            "--blocked-output",
            "progress-start",
            port,
            stdin=subprocess.PIPE,
            env=dict(execution_env, BEAM_PROGRESS="1"),
        ) as child:
            lines = PipeLineReader(child.stdout)
            assert read_line(lines, "initial progress write") == b"progress start reached\n"
            child.send_signal(signal.SIGINT)
            stdout, stderr = child.communicate(input=b"release\n", timeout=WAIT)
            assert decode_json(stdout)["error"]["code"] == "requestCancelled"
            assert child.returncode == 130, stderr
            assert b"Beam request interrupted" in stderr


@pytest.mark.parametrize("kind", ["text", "handle"])
def test_pending_input_sigint_uses_inherited_disposition_before_dispatch(fixture_cli, tmp_path, kind):
    with fixture_cli.spawn("--cli-error", "pre-input", kind, stdin=subprocess.PIPE) as child:
        lines = PipeLineReader(child.stderr)
        assert read_line(lines, "input fixture readiness") == b"fixture-input-ready\n"
        child.send_signal(signal.SIGINT)
        assert child.wait(timeout=WAIT) == -signal.SIGINT
        child.stdin.close()
        stdout, stderr = child.communicate(timeout=WAIT)
        assert stdout == b""
        assert stderr == b""
    assert not (tmp_path / ".beam").exists()


# --- blocked output (a request whose output consumer stops reading) -----------------------------


def fill_pipe(write_fd):
    """Fill an owned pipe so even a small valid write blocks, whatever the platform's capacity."""
    os.set_blocking(write_fd, False)
    for chunk in (b"x" * 4096, b"x"):
        try:
            while True:
                os.write(write_fd, chunk)
        except BlockingIOError:
            pass
    os.set_blocking(write_fd, True)


def wait_pipe_full(child):
    """The child's reply exceeds the pipe capacity: a full, unread pipe means its write is blocked."""
    # Linux only (`F_GETPIPE_SZ`), imported here so the module imports elsewhere.
    import fcntl
    import termios

    capacity = fcntl.fcntl(child.stdout.fileno(), fcntl.F_GETPIPE_SZ)

    def full():
        assert child.poll() is None, "request ended before its output blocked"
        buffered = fcntl.ioctl(child.stdout.fileno(), termios.FIONREAD, b"\0\0\0\0")
        return int.from_bytes(buffered, "little") >= capacity

    wait_until(full, f"the stdout pipe to fill to {capacity} bytes", timeout=WAIT, interval=0.005)


@contextmanager
def blocked_request(fixture_cli, execution_env, stream):
    """A real `save_olean` request whose output blocks; yields the child once blocking is established."""

    def script(connection, request, release):
        if stream == "stderr":
            frame = reply_frame(request, "diagnostic", dict(EVENT_PAYLOADS["diagnostic"], message="x" * 1024))
        else:
            frame = reply_frame(request, "response", {"ok": True, "result": save_receipt("x" * (1024 * 1024))})
        connection.sendall(frame)
        release.wait(WAIT)

    stderr_read = stderr_write = None
    with fake_broker(script) as broker:
        try:
            if stream == "stderr":
                stderr_read, stderr_write = os.pipe()
                fill_pipe(stderr_write)
            with fixture_cli.spawn(
                "--blocked-output",
                stream,
                str(broker.port),
                env=dict(execution_env, BEAM_PROGRESS="0"),
                stderr=stderr_write if stream == "stderr" else subprocess.DEVNULL,
            ) as child:
                if stderr_write is not None:
                    os.close(stderr_write)
                    stderr_write = None
                if stream == "stderr":
                    # The fixture marks entry into the first (already-blocked) stderr write.
                    assert read_line(PipeLineReader(child.stdout), "blocked diagnostic write") == (
                        b"diagnostic write reached\n"
                    )
                else:
                    wait_pipe_full(child)
                yield child
        finally:
            for descriptor in (stderr_read, stderr_write):
                if descriptor is not None:
                    os.close(descriptor)
    assert len(broker.requests) == 1
    assert broker.requests[0]["op"] == "save_olean"
    assert broker.requests[0]["path"] == "Main.lean"


# Linux only: telling that a stdout pipe is full needs its capacity, which only Linux reports
# (`F_GETPIPE_SZ`); macOS grows a pipe's buffer as it is written.
@pytest.mark.on("linux")
@pytest.mark.parametrize("stream", ["stdout", "stdout-progress"])
def test_completed_output_has_default_signal_policy(fixture_cli, execution_env, loopback, stream):
    with blocked_request(fixture_cli, execution_env, stream) as child:
        child.send_signal(signal.SIGINT)
        assert child.wait(timeout=3) == -signal.SIGINT


def test_repeated_sigint_can_terminate_blocked_diagnostic_output(fixture_cli, execution_env, loopback):
    with blocked_request(fixture_cli, execution_env, "stderr") as child:
        child.send_signal(signal.SIGINT)
        with pytest.raises(subprocess.TimeoutExpired):
            child.wait(timeout=0.2)
        child.send_signal(signal.SIGINT)
        assert child.wait(timeout=3) == -signal.SIGINT


@pytest.mark.parametrize("name", ["TERM", "HUP"])
def test_request_does_not_intercept_other_termination_signals(fixture_cli, execution_env, loopback, name):
    with blocked_request(fixture_cli, execution_env, "stderr") as child:
        child.send_signal(sig(name))
        assert child.wait(timeout=3) == -sig(name)
