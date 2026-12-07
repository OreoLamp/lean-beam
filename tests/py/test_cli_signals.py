# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""CLI signal disposition and output-writer faults, observed at the process boundary.

Every case drives the checkout-built `beam-cli-fixture` (modes: tests/lean/BeamTest/Broker/CliFixture.lean;
`--interrupt-watcher` children: tests/lean/BeamTest/Broker/InterruptWatcherTest.lean). Cases that need a
broker run it as a parent-owned fake on loopback.
"""

import fcntl
import os
import signal
import socket
import subprocess
import termios
import threading
import time
from contextlib import contextmanager
from types import SimpleNamespace

import pytest
from beam_test.broker_wire import encode_frame
from beam_test.host_skips import host_skip
from beam_test.json_wire import decode_json, same_json_scalar
from beam_test.pipe_lines import PipeLineReader

pytestmark = pytest.mark.component

WAIT = 5  # seconds; the bound of every readiness wait
SIGNAL_NAMES = {"INT": signal.SIGINT, "TERM": signal.SIGTERM, "HUP": signal.SIGHUP}
HELLO = {"schemaVersion": 1, "identity": {"daemonId": "test-generation", "configHash": "test-config"}}
needs_signals = pytest.mark.usefixtures("default_signals")


@pytest.fixture
def default_signals(capsys):
    """Children inherit this process's dispositions; a fixture that expects death needs them enabled."""
    ignored = [name for name, number in SIGNAL_NAMES.items() if signal.getsignal(number) == signal.SIG_IGN]
    if ignored:
        reason = f"launch this fixture with SIG{', SIG'.join(ignored)} enabled"
        with capsys.disabled():
            host_skip("cli-signals", reason)
        pytest.skip(reason)


@pytest.fixture
def fixture_cli(checkout_binary, execution_env, tmp_path):
    """Run `beam-cli-fixture` to completion, or start it with `spawn`; every child is reaped."""
    binary = str(checkout_binary("beam-cli-fixture"))

    def run(*args, env=None, cwd=None, timeout=15):
        return subprocess.run(
            [binary, *args],
            cwd=cwd or tmp_path,
            env=env or execution_env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=timeout,
            check=False,
        )

    @contextmanager
    def spawn(*args, env=None, **options):
        options.setdefault("stdin", subprocess.DEVNULL)
        options.setdefault("stdout", subprocess.PIPE)
        options.setdefault("stderr", subprocess.PIPE)
        with subprocess.Popen([binary, *args], cwd=tmp_path, env=env or execution_env, **options) as child:
            try:
                yield child
            finally:
                if child.poll() is None:
                    child.kill()
                child.wait(timeout=WAIT)

    return SimpleNamespace(run=run, spawn=spawn)


def read_line(child_reader, what):
    try:
        return child_reader.read_line(deadline=time.monotonic() + WAIT)
    except TimeoutError:
        pytest.fail(f"{what}: no line within {WAIT}s")


def save_receipt(source_hash="saved-source"):
    return {
        "path": "Main.lean",
        "module": "Main",
        "version": 1,
        "sourceHash": source_hash,
        "olean": "Main.olean",
        "ilean": "Main.ilean",
        "c": "Main.c",
        "trace": "Main.trace",
        "oleanServer": "Main.server.olean",
        "oleanPrivate": "Main.private.olean",
        "ir": "Main.ir",
        "irSig": "Main.ir.sig",
        "bc": "Main.bc",
        "sync": {
            "path": "Main.lean",
            "version": 1,
            "diagnostics": {
                "counts": {"error": 0, "warning": 0, "information": 0, "hint": 0, "unknown": 0, "total": 0},
                "items": [],
            },
            "readiness": {
                "saveReady": True,
                "reason": "ok",
                "blockingErrorCount": 0,
                "blockingDiagnostics": [],
                "blockingMessages": [],
            },
        },
    }


EVENT_PAYLOADS = {
    "diagnostic": {
        "path": "Main.lean",
        "uri": "file:///Main.lean",
        "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}},
        "message": "fixture diagnostic",
        "completionBlocking": False,
    },
    "workspaceOutput": {"source": "stderr", "text": "Lake configuration ünïcödé\n", "omittedBefore": False},
    "fileProgress": {"updates": 1, "done": False},
}


@contextmanager
def fake_broker(script):
    """A one-connection broker on loopback. `script(connection, request, release)` runs after the request.

    Leaving the block releases the script, joins the server thread and requires that it raised nothing.
    """
    errors, requests, release = [], [], threading.Event()

    def serve(listener):
        try:
            connection, _ = listener.accept()
            with connection:
                connection.settimeout(WAIT)
                connection.sendall(encode_frame(HELLO))
                with connection.makefile("rb") as incoming:
                    request = decode_json(incoming.read(int(incoming.readline())))
                requests.append(request)
                script(connection, request, release)
        except Exception as error:
            errors.append(error)

    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        listener.settimeout(WAIT)
        server = threading.Thread(target=serve, args=(listener,))
        server.start()
        try:
            yield SimpleNamespace(port=listener.getsockname()[1], requests=requests)
        finally:
            release.set()
            server.join(timeout=WAIT + 1)
    assert not server.is_alive(), "fake broker survived cleanup"
    assert errors == []


def reply_frame(request, kind, payload):
    frame = {"kind": kind, "payload": payload}
    if "clientRequestId" in request:
        frame["clientRequestId"] = request["clientRequestId"]
    return encode_frame(frame)


# --- interrupt watcher (InterruptWatcherTest.child) ---------------------------------------------


def run_watcher_mode(fixture_cli, mode, final_signal):
    """The child exits after its own cleanup, then raises the signal at itself, so death means restored."""
    result = fixture_cli.run("--interrupt-watcher", mode)
    assert result.stdout == b"watcher cleanup complete\n", result.stderr
    assert result.returncode == -final_signal, result.stderr


@needs_signals
@pytest.mark.parametrize("mode", ["return", "throw-INT"])
def test_watcher_release_restores_sigint_default(fixture_cli, mode):
    run_watcher_mode(fixture_cli, mode, signal.SIGINT)


@needs_signals
@pytest.mark.parametrize("name", ["TERM", "HUP"])
def test_watcher_throw_restores_other_owner_signal(fixture_cli, name):
    run_watcher_mode(fixture_cli, "throw-" + name, SIGNAL_NAMES[name])


@needs_signals
@pytest.mark.parametrize("name", ["INT", "TERM", "HUP"])
def test_watcher_delivery_and_later_watcher_are_isolated(fixture_cli, name):
    run_watcher_mode(fixture_cli, "signal-" + name, SIGNAL_NAMES[name])


@needs_signals
@pytest.mark.parametrize("name", ["INT", "TERM", "HUP"])
def test_repeated_signals_leave_owner_scope_alive(fixture_cli, name):
    with fixture_cli.spawn("--interrupt-watcher", "owner-held") as child:
        lines = PipeLineReader(child.stdout)
        assert read_line(lines, "owner watcher ready") == b"owner watcher ready\n"
        child.send_signal(SIGNAL_NAMES[name])
        assert read_line(lines, "owner stop latch") == b"owner stop latched\n"
        child.send_signal(SIGNAL_NAMES[name])
        # A survival check, not an acknowledgement of delivery: the scope stays open until the
        # fixture is killed, so no signal can race teardown.
        with pytest.raises(subprocess.TimeoutExpired):
            child.wait(timeout=0.2)


def test_cancellation_during_owner_acquisition_fails_before_readiness(fixture_cli, checkout_binary, pytestconfig):
    # The child starts a real daemon fixture and plugin from the checkout build tree, located from its cwd.
    checkout_binary("beam-daemon-fixture")
    result = fixture_cli.run("--interrupt-watcher", "owner-acquisition", cwd=pytestconfig.rootpath, timeout=30)
    assert result.returncode == 130, result.stderr
    assert decode_json(result.stdout)["error"]["code"] == "requestCancelled"
    assert b"Beam request interrupted" in result.stderr


@needs_signals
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


@needs_signals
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
    capacity = fcntl.fcntl(child.stdout.fileno(), fcntl.F_GETPIPE_SZ)
    deadline = time.monotonic() + WAIT
    while time.monotonic() < deadline:
        assert child.poll() is None, "request ended before its output blocked"
        buffered = fcntl.ioctl(child.stdout.fileno(), termios.FIONREAD, b"\0\0\0\0")
        if int.from_bytes(buffered, "little") >= capacity:
            return
        time.sleep(0.005)
    pytest.fail(f"stdout pipe never filled to {capacity} bytes")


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
                start_new_session=True,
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


@needs_signals
@pytest.mark.parametrize("stream", ["stdout", "stdout-progress"])
def test_completed_output_has_default_signal_policy(fixture_cli, execution_env, loopback, stream):
    with blocked_request(fixture_cli, execution_env, stream) as child:
        child.send_signal(signal.SIGINT)
        assert child.wait(timeout=3) == -signal.SIGINT


@needs_signals
def test_repeated_sigint_can_terminate_blocked_diagnostic_output(fixture_cli, execution_env, loopback):
    with blocked_request(fixture_cli, execution_env, "stderr") as child:
        child.send_signal(signal.SIGINT)
        with pytest.raises(subprocess.TimeoutExpired):
            child.wait(timeout=0.2)
        child.send_signal(signal.SIGINT)
        assert child.wait(timeout=3) == -signal.SIGINT


@needs_signals
@pytest.mark.parametrize("name", ["TERM", "HUP"])
def test_request_does_not_intercept_other_termination_signals(fixture_cli, execution_env, loopback, name):
    with blocked_request(fixture_cli, execution_env, "stderr") as child:
        child.send_signal(SIGNAL_NAMES[name])
        assert child.wait(timeout=3) == -SIGNAL_NAMES[name]


# --- output-writer faults ------------------------------------------------------------------------


@pytest.fixture
def exchange(fixture_cli, execution_env, loopback):
    """Run a `save_olean` request against a fake broker that replies with `response`.

    With a `stderr-*` stream the broker first sends one `event_kind` event and holds its reply until
    the fixture's failing stderr acknowledges the failure on stdout, so no timing is assumed.
    """

    def run(stream, response, event_kind="diagnostic"):
        failed = threading.Event()

        def script(connection, request, release):
            if stream.startswith("stderr-"):
                connection.sendall(reply_frame(request, event_kind, EVENT_PAYLOADS[event_kind]))
                if not failed.wait(WAIT):
                    raise TimeoutError("stderr writer never failed")
            if response is not None:
                connection.sendall(reply_frame(request, "response", response))

        env = dict(
            execution_env, BEAM_PROGRESS="1" if event_kind == "fileProgress" else "0", BEAM_REQUEST_ID="writer-test"
        )
        with fake_broker(script) as broker:
            with fixture_cli.spawn("--blocked-output", stream, str(broker.port), env=env) as child:
                try:
                    if stream.startswith("stderr-"):
                        marker = read_line(PipeLineReader(child.stdout), "stderr failure acknowledgement")
                        assert marker == b"fixture stderr failed\n"
                    failed.set()
                    stdout, stderr = child.communicate(timeout=10)
                finally:
                    failed.set()
        request = broker.requests[0]
        assert (request["clientRequestId"], request["op"], request["path"]) == (
            "writer-test",
            "save_olean",
            "Main.lean",
        )
        stderr = stderr.decode("utf-8")
        assert "uncaught exception:" not in stderr
        return SimpleNamespace(returncode=child.returncode, stdout=stdout, stderr=stderr)

    return run


def completed_reply(result, *, ok):
    reply = decode_json(result.stdout)
    assert reply["ok"] is ok
    assert reply["client_request_id"] == "writer-test"
    return reply["result"] if ok else reply["error"]


def assert_saved_identity(saved):
    assert saved["path"] == "Main.lean"
    assert saved["source_hash"] == "saved-source"


@pytest.mark.parametrize("event_kind", ["diagnostic", "workspaceOutput", "fileProgress"])
def test_optional_stderr_failure_preserves_completed_receipt(exchange, event_kind):
    result = exchange("stderr-fails", {"ok": True, "result": save_receipt()}, event_kind)
    assert result.returncode == 0, result.stderr
    assert_saved_identity(completed_reply(result, ok=True))


def test_optional_stderr_flush_failure_preserves_completed_receipt(exchange):
    result = exchange("stderr-flush-fails", {"ok": True, "result": save_receipt()})
    assert result.returncode == 0, result.stderr
    assert_saved_identity(completed_reply(result, ok=True))
    assert "fixture diagnostic" in result.stderr


def test_incomplete_progress_survives_failed_display_in_the_result(exchange):
    response = {"ok": True, "result": save_receipt(), "fileProgress": {"updates": 4, "done": False}}
    result = exchange("stderr-fails", response)
    assert result.returncode == 0, result.stderr
    reply = decode_json(result.stdout)
    assert reply["ok"] is True
    progress = reply["result"]["document_progress"]
    assert same_json_scalar(progress["updates"], 4), progress
    assert progress["done"] is False
    assert "document_progress" not in reply


def test_recovered_stderr_explains_display_failure_without_changing_result(exchange):
    result = exchange("stderr-fails-once", {"ok": True, "result": save_receipt()})
    assert result.returncode == 0, result.stderr
    assert_saved_identity(completed_reply(result, ok=True))
    assert "beam[writer-test]: some workspace output could not be displayed" in result.stderr
    assert "request outcome is unchanged" in result.stderr


def test_optional_stderr_failure_preserves_committed_error_receipt(exchange):
    response = {
        "ok": False,
        "error": {
            "code": "contentModified",
            "message": "checkpoint saved, document changed",
            "data": {"reason": "savedDocumentChanged", "saved": save_receipt(), "closed": False},
        },
    }
    result = exchange("stderr-fails", response)
    assert result.returncode == 1, result.stderr
    error = completed_reply(result, ok=False)
    assert error["code"] == "contentModified"
    assert error["data"]["closed"] is False
    assert_saved_identity(error["data"]["saved"])


def test_optional_stderr_failure_preserves_unconfirmed_delivery(exchange):
    result = exchange("stderr-fails", None)
    assert result.returncode == 1, result.stderr
    error = completed_reply(result, ok=False)
    assert error["code"] == "brokerUnavailable"
    assert error["data"]["operation_may_have_completed"] is True
    assert "operation may have completed" in error["message"]


@pytest.mark.parametrize("stream", ["stdout-fails", "stdout-flush-fails"])
@pytest.mark.parametrize("committed_error", [False, True], ids=["success", "error"])
def test_final_stdout_write_is_never_replaced(exchange, stream, committed_error):
    if committed_error:
        response = {
            "ok": False,
            "error": {"code": "contentModified", "message": "checkpoint saved", "data": {"saved": save_receipt()}},
        }
        prefix = b'{"ok":false,'
    else:
        response = {"ok": True, "result": save_receipt()}
        prefix = b'{"ok":true,"'
    result = exchange(stream, response)
    assert result.returncode == 1, result.stderr
    assert "fixture response write attempts: 1" in result.stderr
    assert "could not write the final JSON response" in result.stderr
    assert "operation may have completed" not in result.stderr
    if stream == "stdout-flush-fails":
        # The write completed and only the flush failed: the reply is whole, and still the only one.
        payload = completed_reply(result, ok=not committed_error)
        if committed_error:
            assert payload["code"] == "contentModified"
            assert_saved_identity(payload["data"]["saved"])
        else:
            assert_saved_identity(payload)
    else:
        assert result.stdout == prefix


@pytest.mark.parametrize("stream", ["stdout-fails", "stdout-flush-fails"])
def test_owner_cleanup_failure_after_final_output_never_replaces_reply(fixture_cli, stream):
    result = fixture_cli.run("--cli-error", "owner-output", stream)
    stderr = result.stderr.decode("utf-8")
    assert result.returncode == 1, stderr
    assert "fixture owner cleanup failed" in stderr
    assert "fixture response write attempts: 1" in stderr
    assert "uncaught exception:" not in stderr
    if stream == "stdout-flush-fails":
        reply = decode_json(result.stdout)
        assert reply["ok"] is True
        assert reply["result"]["state"] == "running"
    else:
        assert result.stdout == b'{"ok":true,"'
