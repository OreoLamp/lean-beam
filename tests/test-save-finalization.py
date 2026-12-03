#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""Private preparation preserves canonical checkpoints and exact finalization identity."""

import argparse
import concurrent.futures
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path

from beam_test.cleanup import cleanup_on_exit
from beam_test.host_skips import host_skip, require_loopback
from beam_test.preflight import require_executable, require_fixture_filesystem, require_pinned_sdk
from beam_test.test_env import prepare_execution_environment, prepare_legacy_python
from mcp_test_util import shared_lib_name

if __name__ == "__main__":
    prepare_legacy_python()

REPO = Path(__file__).resolve().parent.parent
WORKSPACE = "save-finalization-test"
REPLY_CASES = [
    "remote-invalid-params",
    "remote-owner-loss",
    "remote-cancelled",
    "malformed-completion",
    "handler-failure",
    "cancelled-handler-failure",
    "cancelled-remote-owner-loss",
    "remote-worker-crashed",
    "cancelled-remote-worker-crashed",
]
REPLY_CASES += ["ordinary-" + case for case in REPLY_CASES]
WRITE_CASES = [prefix + case for prefix in ("", "ordinary-") for case in ("uncertain-save", "uncertain-save-flush")]
WORKER_CANCEL_CASES = [
    prefix + "cancel-prepared-" + operation for prefix in ("", "module-") for operation in ("save", "close")
]
PRIVATE_GATE_OWNER_CASES = {
    *WORKER_CANCEL_CASES,
    "workspace-replace",
    "backend-restart",
    "distinct-runtime",
    "uncertain-close",
}
PREPARE_GATE_CASES = {"preflight-exclusive", "cancel-before-dispatch", "before-dispatch"}
CLEANUP_CASES = ["preparation-cleanup-failure"]
OWNER_CASES = (
    [
        "workspace-replace",
        "backend-restart",
        "distinct-runtime",
        "delayed-admission",
        "uncertain-close",
        "rejected-close",
    ]
    + REPLY_CASES
    + WRITE_CASES
    + WORKER_CANCEL_CASES
    + CLEANUP_CASES
)
CLOSING_CASES = [
    "exclusive",
    "preflight-exclusive",
    "cancel-before-dispatch",
    "cancel-close",
    "cancel-failed-close",
    "failed-close",
]
CASES = ["exact", "save-update", "save-reopen", "save-reopen-identical", "drop", "before-dispatch"]
CASES += CLOSING_CASES
CASES += OWNER_CASES
SOURCE = "def bVal : Nat := 11\nexample : True := by\n  trivial\n"


def private_gate_plugin(plugin):
    return plugin.with_name(plugin.name.replace("Beam_LSP", "BeamPrivateSaveGate"))


def wait_until(predicate, timeout, label):
    deadline = time.monotonic() + timeout
    while not predicate():
        if time.monotonic() >= deadline:
            raise AssertionError(f"timed out waiting for {label}")
        time.sleep(0.01)


def receive(sock, size):
    result = bytearray()
    while len(result) < size:
        chunk = sock.recv(size - len(result))
        assert chunk, "broker closed the response stream"
        result.extend(chunk)
    return result


def request(port, op, *, wait_seconds=45, **fields):
    payload = {"op": op, **fields}
    if op != "shutdown":
        payload["workspaceId"] = WORKSPACE
    raw = json.dumps(payload).encode()
    with socket.create_connection(("127.0.0.1", port), timeout=wait_seconds) as sock:
        sock.sendall(str(len(raw)).encode() + b"\n" + raw)
        while True:
            header = bytearray()
            while (byte := receive(sock, 1)) != b"\n":
                header.extend(byte)
            envelope = json.loads(receive(sock, int(header)))
            if envelope["kind"] == "response":
                return envelope["payload"]


def ok(response):
    assert response["ok"], response
    return response["result"]


def assert_no_error_receipts(response, *fields):
    error = response["error"]
    assert isinstance(error, dict), response
    if "data" in error:
        data = error["data"]
        assert isinstance(data, dict), response
        assert data.keys().isdisjoint(fields), response


def artifact_paths(saved):
    fields = ("olean", "ilean", "c", "trace", "oleanServer", "oleanPrivate", "ir", "irSig", "bc")
    assert all(field in saved for field in fields[:4]), saved
    return [Path(saved[field]) for field in fields if saved.get(field)]


def checkpoint(saved):
    return {path: (path.read_bytes(), path.stat().st_mtime_ns) for path in artifact_paths(saved)}


def assert_checkpoint_unchanged(prior):
    assert {path: (path.read_bytes(), path.stat().st_mtime_ns) for path in prior} == prior


def private_paths(params):
    fields = ["oleanFile", "ileanFile", "cFile"]
    assert all(isinstance(params.get(field), str) for field in fields), params
    paths = [Path(params[field]) for field in fields]
    if params.get("bcFile"):
        paths.append(Path(params["bcFile"]))
    paths.extend(Path(value) for value in (params.get("moduleArtifacts") or {}).values())
    return paths


def assert_private_cleaned(params, project):
    for path in private_paths(params):
        assert path.parent.name.startswith(".beam-publication-"), path
        assert not path.exists(), path
        assert not path.parent.exists(), path.parent
        assert not Path(str(path.parent) + ".claim").exists(), path.parent
    # Include the trace's private directory, which is owned by the broker rather than the worker.
    assert not list(project.rglob(".beam-publication-*")), project


def assert_canonical_present(saved):
    for path in artifact_paths(saved):
        assert path.is_file(), path
        assert not path.parent.name.startswith(".beam-publication-"), path


def tracked(port):
    view = ok(request(port, "open_docs"))
    return next((f for f in view.get("session", {}).get("files", []) if f["path"] == "Main.lean"), None)


def stop_broker(proc, port, base):
    log = base / "daemon.log"
    problems = []
    try:
        (base / "release").touch()
    except OSError as error:
        problems.append(f"could not release the fixture gate ({error})")

    # Keep daemon/backend in the external watchdog's group. Helper jobs have their own
    # broker-owned groups and terminate on owner-pipe loss.
    before_shutdown = proc.poll()
    if before_shutdown is not None:
        problems.append(f"daemon exited before shutdown with status {before_shutdown}")
    elif port is not None:
        try:
            response = request(port, "shutdown", wait_seconds=3)
            result = response.get("result") if isinstance(response, dict) else None
            if (
                not isinstance(result, dict)
                or result.get("shutdown") is not True
                or response.get("ok") is not True
                or "error" in response
            ):
                problems.append(f"daemon rejected shutdown ({response})")
        except (OSError, AssertionError, ValueError, TypeError, KeyError) as error:
            problems.append(f"shutdown request failed ({error})")

    try:
        status = proc.wait(timeout=5)
        if status != 0 and before_shutdown is None:
            problems.append(f"daemon exited with status {status}")
    except subprocess.TimeoutExpired:
        problems.append("daemon required a forced kill after the shutdown deadline")
        try:
            proc.kill()
            proc.wait(timeout=5)
        except (OSError, subprocess.TimeoutExpired) as error:
            problems.append(f"could not confirm daemon exit ({error})")
    if problems:
        raise RuntimeError(f"Save fixture teardown failed: {', '.join(problems)}. See {log}")


@contextmanager
def broker(base, lean, plugin, daemon, gate_operation):
    project = base / "project"
    project.mkdir()
    worker_gate = gate_operation == "artifacts"
    selected_plugin = private_gate_plugin(plugin) if worker_gate else plugin
    plugin_args = "moreGlobalServerArgs = " + json.dumps([f"--plugin={plugin}"]) + "\n" if worker_gate else ""
    (project / "lakefile.toml").write_text('name = "Main"\n' + plugin_args + '[[lean_lib]]\nname = "Main"\n')
    (project / "lean-toolchain").write_text((REPO / "lean-toolchain").read_text())
    source = project / "Main.lean"
    source.write_text(SOURCE)
    bound_port = base / "bound-port"
    port = None
    with (base / "daemon.log").open("w") as log:
        proc = subprocess.Popen(
            [
                str(daemon),
                "--root",
                str(project),
                "--port",
                "0",
                "--bound-port-file",
                str(bound_port),
                "--workspace-id",
                WORKSPACE,
                "--lean-cmd",
                str(lean),
                "--lean-plugin",
                str(selected_plugin),
            ],
            cwd=REPO,
            stdout=log,
            stderr=log,
            env=prepare_execution_environment(
                base,
                overrides={
                    "BEAM_TEST_SAVE_GATE_DIR": base,
                    "BEAM_TEST_SAVE_GATE_OP": gate_operation,
                    "BEAM_PRIVATE_EFFECT_GATE": base if worker_gate else "",
                    "BEAM_PRIVATE_EFFECT_PHASE": "after-serialization" if worker_gate else "",
                },
            ),
        )
        with cleanup_on_exit(lambda: stop_broker(proc, port, base)):

            def ready():
                assert proc.poll() is None, (base / "daemon.log").read_text()
                return bound_port.is_file()

            wait_until(ready, 15, "broker listener")
            port = int(bound_port.read_text(encoding="utf-8"))
            assert 0 < port < 65536, port
            yield port, source


def closing_case(base, case, lean, plugin, daemon):
    operation = "prepare-save" if case in PREPARE_GATE_CASES else "artifacts"
    with broker(base, lean, plugin, daemon, operation) as (port, source):
        initial = ok(request(port, "sync_file", path="Main.lean"))
        seed = ok(
            request(
                port,
                "run_at",
                path="Main.lean",
                version=initial["version"],
                line=2,
                character=2,
                text="skip",
                storeHandle=True,
            )
        )
        prior = checkpoint(ok(request(port, "save_olean", path="Main.lean")))
        (base / "enabled").touch()
        spec = None
        with concurrent.futures.ThreadPoolExecutor(max_workers=1) as executor:
            pending = executor.submit(
                request, port, "close", path="Main.lean", saveArtifacts=True, clientRequestId="closing-save"
            )
            try:
                wait_until(
                    lambda: (base / "entered").exists() or (base / "entered.json").exists(),
                    35,
                    "reserved close-save preparation",
                )
                if operation == "artifacts":
                    spec = json.loads((base / "entered.json").read_text())["params"]
                    assert all(path not in prior for path in private_paths(spec)), spec
                conflicts = [
                    ("update_file", {}),
                    ("sync_file", {}),
                    ("refresh_file", {}),
                    ("close", {}),
                    ("close", {"saveArtifacts": True}),
                    ("save_olean", {}),
                    ("hover", {"version": initial["version"], "line": 0, "character": 4}),
                    ("run_with", {"handle": seed["handle"], "text": "skip"}),
                    ("release", {"handle": seed["handle"]}),
                ]
                for op, fields in conflicts:
                    response = request(port, op, path="Main.lean", wait_seconds=3, **fields)
                    assert not response["ok"], (case, op, response)
                    assert response["error"]["code"] == "contentModified", response
                    assert response["error"]["data"]["reason"] == "documentClosing", response
                observed_document = tracked(port)
                assert observed_document["version"] == initial["version"]
                # The reservation is per canonical document, not per workspace or save mutex.
                (source.parent / "Other.lean").write_text("def other : Nat := 42\n")
                ok(request(port, "sync_file", path="Other.lean", wait_seconds=10))
                if case in ("cancel-close", "cancel-failed-close", "cancel-before-dispatch"):
                    # The gate holds preparation before canonical commit.
                    assert_checkpoint_unchanged(prior)
                    cancellation = ok(request(port, "cancel", cancelRequestId="closing-save"))
                    assert cancellation["cancelled"]
                    if case != "cancel-before-dispatch":
                        try:
                            pending.result(timeout=0.1)
                        except concurrent.futures.TimeoutError:
                            pass
                        else:
                            raise AssertionError("cancelled artifact producer completed before explicit release")
                    if case == "cancel-failed-close":
                        Path(spec["cFile"]).unlink()
                    (base / "release").touch()
                elif case == "failed-close":
                    Path(spec["cFile"]).unlink()
                    (base / "release").touch()
                else:
                    (base / "release").touch()
                response = pending.result(timeout=35)
            finally:
                (base / "release").touch()
        (base / "response.json").write_text(json.dumps(response, indent=2) + "\n")
        if case in ("cancel-close", "cancel-failed-close", "cancel-before-dispatch", "failed-close"):
            assert not response["ok"], response
            assert_no_error_receipts(response, "saved")
            assert_checkpoint_unchanged(prior)
            if case in ("cancel-close", "cancel-failed-close", "cancel-before-dispatch"):
                assert response["error"]["code"] == "requestCancelled", response
            if spec and case in ("cancel-close", "cancel-failed-close", "failed-close"):
                assert_private_cleaned(spec, source.parent)
            observed_document = tracked(port)
            assert observed_document["checkpointed"] is True, response
            # Precommit failure releases admission and retains the live document/handle.
            ok(request(port, "run_with", path="Main.lean", handle=seed["handle"], text="trivial"))
            (base / "enabled").unlink()
            ok(request(port, "close", path="Main.lean", saveArtifacts=True))
        else:
            result = ok(response)
            assert result["closed"] is True, response
            assert_canonical_present(result["saved"])
            if spec:
                assert_private_cleaned(spec, source.parent)
        observed_document = tracked(port)
        assert observed_document is None
        # A fresh caller is free to reopen after closure.
        reopened = ok(request(port, "sync_file", path="Main.lean"))
        assert reopened["version"] == 1
    print(f"save finalization ({case}): passed", flush=True)


def check_case(base, case, lean, plugin, daemon):
    base.mkdir()
    if case in CLOSING_CASES:
        closing_case(base, case, lean, plugin, daemon)
        return
    if case in OWNER_CASES:
        # A real chmod-based removal failure needs an unprivileged POSIX account.
        # Portable outcome tests cover the same cleanup receipt on other hosts.
        if case in CLEANUP_CASES and os.name != "posix":
            return  # The chmod fault is POSIX-only.
        if case in CLEANUP_CASES and os.geteuid() == 0:
            host_skip(case, "run as an unprivileged POSIX user")
            return
        project = base / "project"
        project.mkdir()
        worker_gate = case in PRIVATE_GATE_OWNER_CASES
        plugin_args = "moreGlobalServerArgs = " + json.dumps([f"--plugin={plugin}"]) + "\n" if worker_gate else ""
        (project / "lakefile.toml").write_text('name = "Main"\n' + plugin_args + '[[lean_lib]]\nname = "Main"\n')
        (project / "lean-toolchain").write_text((REPO / "lean-toolchain").read_text())
        (project / "Main.lean").write_text(("module\npublic " if case.startswith("module-") else "") + SOURCE)
        selected_plugin = private_gate_plugin(plugin) if worker_gate else plugin
        environment = dict(
            BEAM_TEST_SAVE_GATE_DIR=str(base),
            BEAM_TEST_SAVE_GATE_OP=(
                "prepare-save" if case in WRITE_CASES or case in REPLY_CASES or case in CLEANUP_CASES else "artifacts"
            ),
            BEAM_PRIVATE_EFFECT_GATE=str(base) if worker_gate else "",
            BEAM_PRIVATE_EFFECT_PHASE="after-serialization" if worker_gate else "",
        )
        if case in CLEANUP_CASES:
            helper_temporary = base / "helper-temporary"
            helper_temporary.mkdir()
            environment.update(TMPDIR=str(helper_temporary), TMP=str(helper_temporary), TEMP=str(helper_temporary))
        subprocess.run(
            [
                str(daemon),
                "--lean-cmd",
                str(lean),
                "--lean-plugin",
                str(selected_plugin),
                "save-owner-test",
                case,
                str(project),
            ],
            cwd=REPO,
            check=True,
            timeout=60,
            env=prepare_execution_environment(base, overrides=environment),
        )
        return
    before_dispatch = case == "before-dispatch"
    with broker(base, lean, plugin, daemon, "prepare-save" if before_dispatch else "artifacts") as (port, source):
        initial = ok(request(port, "sync_file", path="Main.lean"))
        prior_artifacts = checkpoint(ok(request(port, "save_olean", path="Main.lean")))
        (base / "enabled").touch()
        close_after = case in ("exact", "drop")
        with concurrent.futures.ThreadPoolExecutor(max_workers=1) as executor:
            pending = executor.submit(
                request,
                port,
                "close" if close_after else "save_olean",
                path="Main.lean",
                **({"saveArtifacts": True} if close_after else {}),
            )
            try:
                entered = base / ("entered" if before_dispatch else "entered.json")
                wait_until(entered.exists, 35, "save preparation")
                spec = None if before_dispatch else json.loads(entered.read_text())["params"]
                if spec:
                    assert all(path.is_file() for path in private_paths(spec)), spec
                    assert all(path not in prior_artifacts for path in private_paths(spec)), spec
                assert_checkpoint_unchanged(prior_artifacts)
                version = initial["version"]
                handle = None
                if case == "drop":
                    ok(request(port, "drop_workspace"))
                elif case != "exact":
                    if "reopen" in case or before_dispatch:
                        ok(request(port, "close", path="Main.lean"))
                    if "identical" not in case and not before_dispatch:
                        source.write_text(SOURCE.replace("11", "22"))
                    update = ok(request(port, "update_file", path="Main.lean"))
                    version = update["version"]
                    # Identical text keeps its version across close and reopen; changed text never
                    # reuses an earlier one.
                    assert version == (1 if "identical" in case or before_dispatch else 2), update
                    # A fresh replacement context must survive refused old finalization.
                    seed = ok(
                        request(
                            port,
                            "run_at",
                            path="Main.lean",
                            version=version,
                            line=2,
                            character=2,
                            text="skip",
                            storeHandle=True,
                        )
                    )
                    handle = seed["handle"]
                    observed_document = tracked(port)
                    assert observed_document["checkpointed"] is False
                (base / "release").touch()
                response = pending.result(timeout=35)
            finally:
                (base / "release").touch()
        (base / "response.json").write_text(json.dumps(response, indent=2) + "\n")
        print(f"save finalization ({case}): {json.dumps(response)}", flush=True)
        if case == "exact":
            result = ok(response)
            assert result["closed"] is True
            assert_canonical_present(result["saved"])
            assert_private_cleaned(spec, source.parent)
            observed_document = tracked(port)
            assert observed_document is None
        elif case == "drop":
            assert not response["ok"] and response["error"]["code"] == "contentModified", response
            assert_no_error_receipts(response, "saved", "closed")
            assert response["fileProgress"]["done"] is True
            assert_checkpoint_unchanged(prior_artifacts)
        else:
            assert not response["ok"] and response["error"]["code"] == "contentModified", response
            if "reopen" not in case:
                assert response["error"]["data"]["reason"] == "documentChanged", response
            # Closing a worker while its real artifact request is held can reject that request
            # before it reaches the broker's final document-basis check. The replacement state
            # and checkpoint assertions below cover either acceptance boundary.
            assert_no_error_receipts(response, "saved")
            assert_checkpoint_unchanged(prior_artifacts)
            if before_dispatch:
                assert not list(source.parent.rglob(".beam-publication-*")), "stale basis reached artifact preparation"
            current = tracked(port)
            assert current and current["version"] == version and not current["checkpointed"], current
            continued = ok(request(port, "run_with", path="Main.lean", handle=handle, text="trivial"))
            assert continued["success"], continued
            assert source.read_text() == (
                SOURCE if "identical" in case or before_dispatch else SOURCE.replace("11", "22")
            )
    print(f"save finalization ({case}): passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", choices=CASES)
    parser.add_argument("--keep", type=Path)
    args = parser.parse_args()
    cases = [args.case] if args.case else CASES
    socket_cases = [case for case in cases if case not in OWNER_CASES]
    if socket_cases:
        require_loopback()
    prefix = require_pinned_sdk(REPO / "lean-toolchain")
    exe = ".exe" if os.name == "nt" else ""
    lean = prefix / "bin" / ("lean" + exe)
    plugin = REPO / ".lake/build/lib" / shared_lib_name()
    daemon = REPO / ".lake/build/bin" / ("beam-daemon-fixture" + exe)
    require_executable(lean, f"Use a complete SDK at {prefix}.")
    require_executable(daemon, "Run lake build beam-daemon-fixture first.")
    plugins = [plugin]
    if PRIVATE_GATE_OWNER_CASES.intersection(cases) or set(socket_cases) - PREPARE_GATE_CASES:
        plugins.append(private_gate_plugin(plugin))
    for required in plugins:
        if not required.is_file():
            parser.error(f"Missing plugin {required}. Run lake build Beam.LSP:shared BeamPrivateSaveGate:shared.")

    def run(base):
        require_fixture_filesystem(base)
        for case in cases:
            check_case(base / case, case, lean, plugin, daemon)

    if args.keep:
        args.keep.mkdir(parents=True, exist_ok=False)
        run(args.keep.resolve())
    else:
        base = Path(tempfile.mkdtemp(prefix="beam-save-finalization-")).resolve()
        try:
            run(base)
        except BaseException:
            print(f"retained save finalization scratch: {base}", file=sys.stderr, flush=True)
            raise
        else:
            shutil.rmtree(base)


if __name__ == "__main__":
    main()
