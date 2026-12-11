# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The checkout-built `beam-cli-fixture` and a one-connection fake broker on loopback.

Fixture modes: tests/lean/BeamTest/Broker/CliFixture.lean; `--interrupt-watcher` children:
tests/lean/BeamTest/Broker/InterruptWatcherTest.lean. Used by the CLI signal and output-fault cases.
"""

import socket
import subprocess
import threading
import time
from contextlib import contextmanager
from types import SimpleNamespace

import pytest

from beam_test.broker_wire import encode_frame
from beam_test.json_wire import decode_json

WAIT = 5  # seconds; the bound of every readiness wait
HELLO = {"schemaVersion": 1, "identity": {"daemonId": "test-generation", "configHash": "test-config"}}


@pytest.fixture
def fixture_cli(products, spawn, execution_env, tmp_path):
    """Run `beam-cli-fixture` to completion, or start it with `spawn`; every child is reaped.

    Children start with default `SIGINT`/`SIGTERM`/`SIGHUP` dispositions whatever this process
    ignores, since these tests expect signals to end them.
    """
    binary = products("beam-cli-fixture")

    def run(*args, env=None, cwd=None, timeout=15):
        output = {}

        def observe(out, err):
            output.update(stdout=out.buffer.read(), stderr=err.buffer.read())

        command = [binary, *args]
        result = spawn.run(
            command, cwd=cwd or tmp_path, env=env or execution_env, timeout=timeout, reset_signals=True, observe=observe
        )
        return SimpleNamespace(returncode=result.returncode, **output)

    @contextmanager
    def start(*args, env=None, **options):
        options.setdefault("stdin", subprocess.DEVNULL)
        options.setdefault("stdout", subprocess.PIPE)
        options.setdefault("stderr", subprocess.PIPE)
        command = [binary, *args]
        with spawn.Owned(command, cwd=tmp_path, env=env or execution_env, reset_signals=True, **options) as child:
            yield child

    return SimpleNamespace(run=run, spawn=start)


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
