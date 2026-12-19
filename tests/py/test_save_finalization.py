# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Private save preparation preserves the canonical checkpoint and exact finalization identity.

Every case here holds a close-save, which stays at this level until close-save is decided (D4 F24);
the `save_olean` owner cases are registered engine cases (`broker.save-owner.*`).

Socket cases drive a standalone `beam-daemon-fixture` broker over loopback with a real Lean worker.
Owner cases run `beam-daemon-fixture save-owner-test <case>`, which exercises the in-process owner
(`tests/lean/BeamTest/Broker/SaveOwnerTest.lean`) and fails through its exit status.

Both hold an admitted save at an explicit gate: the helper gate (`BEAM_TEST_SAVE_GATE_*`, operation
`prepare-save`) before preparation, or the worker gate (`BeamPrivateSaveGate` plugin, operation
`artifacts`) while the worker holds its private artifacts. Gates reach the helper and the worker as
the fixture runtime's own child environment (`--child-env`); the daemon's environment carries none.
Each case records the gate receipt (`entered` or `entered.json`) before it measures anything, and
every wait ends at the daemon's exit or the held request's completion, not only at its deadline.
Gate files, the daemon log and the final response stay under the case's `tmp_path` as failure
evidence.
"""

import json
import os
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path

import pytest
from beam_test import REPO_ROOT, processes
from beam_test.cleanup import cleanup_on_exit
from beam_test.env import apply_overrides
from beam_test.installation import PLUGIN
from beam_test.pid_receipts import read_pid_receipt
from beam_test.polling import wait_until
from beam_test.processes import run
from beam_test.sdk import exe
from beam_test.standalone_broker import request as broker_request
from beam_test.standalone_broker import stop_standalone_broker

WORKSPACE = "save-finalization-test"
SOURCE = "def bVal : Nat := 11\nexample : True := by\n  trivial\n"
GATE_WAIT_SECONDS = 35
ARTIFACT_FIELDS = ("olean", "ilean", "c", "trace", "oleanServer", "oleanPrivate", "ir", "irSig", "bc")

# Owner cases, each held at the gate named by `gate_operation`, ordered by what their fault perturbs.
REPLY_FAULTS = [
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
# Each runs under close-save; the `save_olean` variants are engine cases.
REPLY_CASES = REPLY_FAULTS
WRITE_CASES = ["uncertain-save", "uncertain-save-flush"]
CANCEL_CASES = ["cancel-prepared-close", "module-cancel-prepared-close"]
OWNER_LIFECYCLE_CASES = ["workspace-replace", "backend-restart", "distinct-runtime"]
OWNER_ADMISSION_CASES = ["delayed-admission", "uncertain-close", "late-private-completion", "rejected-close"]
# These owner cases need the worker gate; the rest are held at the helper's prepare-save gate or ungated.
WORKER_GATED = {*CANCEL_CASES, *OWNER_LIFECYCLE_CASES, "uncertain-close", "late-private-completion"}
HELPER_GATED = {*WRITE_CASES, "preparation-cleanup-failure"}
SYNTHETIC_REPLY = set(REPLY_CASES)


@dataclass(frozen=True)
class SaveTools:
    lean: Path
    plugin: Path
    gate_plugin: Path
    daemon: Path
    cwd: Path
    env: dict


@pytest.fixture
def save_tools(products, repo_sdk, execution_env):
    plugin = REPO_ROOT / ".lake/build/lib" / PLUGIN
    gate_plugin = plugin.with_name(plugin.name.replace("Beam_LSP", "BeamPrivateSaveGate"))
    for required in (plugin, gate_plugin):
        if not required.is_file():
            pytest.fail(f"missing plugin {required}; run `lake build Beam.LSP:shared BeamPrivateSaveGate:shared`")
    # The gated helper child selects `lean` by name; resolve it to the admitted SDK, not a host shim.
    env = dict(execution_env, PATH=f"{repo_sdk / 'bin'}{os.pathsep}{execution_env['PATH']}")
    return SaveTools(
        lean=repo_sdk / f"bin/{exe('lean')}",
        plugin=plugin,
        gate_plugin=gate_plugin,
        daemon=products("beam-daemon-fixture"),
        # The fixture resolves its default plugin as `.lake/build/lib` relative to its working directory,
        # including in the helper child it spawns, so the checkout is the working directory.
        cwd=REPO_ROOT,
        env=env,
    )


def write_project(project, tools, *, worker_gate, source, toolchain):
    project.mkdir()
    plugin_args = f"moreGlobalServerArgs = {json.dumps([f'--plugin={tools.plugin}'])}\n" if worker_gate else ""
    (project / "lakefile.toml").write_text('name = "Main"\n' + plugin_args + '[[lean_lib]]\nname = "Main"\n')
    (project / "lean-toolchain").write_text(toolchain)
    # Exact bytes: text mode would write CRLF on Windows, a different source from every other OS.
    (project / "Main.lean").write_bytes(source.encode())


def gate_arguments(base, *, operation, worker_gate, phase="after-serialization", fake_prepare=False):
    """The fixture runtime's child environment: the helper gate, plus the worker gate when loaded."""
    entries = {"BEAM_TEST_SAVE_GATE_DIR": base, "BEAM_TEST_SAVE_GATE_OP": operation}
    if worker_gate:
        entries |= {"BEAM_PRIVATE_EFFECT_GATE": base, "BEAM_PRIVATE_EFFECT_PHASE": phase}
    if fake_prepare:
        entries["BEAM_TEST_FAKE_PREPARE_SAVE"] = "1"
    return [arg for name, value in entries.items() for arg in ("--child-env", f"{name}={value}")]


def ok(response):
    assert response["ok"] is True, response
    return response["result"]


def assert_no_error_receipts(response, *fields):
    error = response["error"]
    assert isinstance(error, dict), response
    if "data" in error:
        data = error["data"]
        assert isinstance(data, dict), response
        assert data.keys().isdisjoint(fields), response


def artifact_paths(saved):
    assert all(field in saved for field in ARTIFACT_FIELDS[:4]), saved
    return [Path(saved[field]) for field in ARTIFACT_FIELDS if saved.get(field)]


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


class Broker:
    """A ready standalone broker and the gate directory shared with its helper and worker."""

    def __init__(self, base, port, proc, gate_operation):
        self.base = base
        self.port = port
        self.proc = proc
        self.gate_operation = gate_operation
        self.project = base / "project"
        self.source = self.project / "Main.lean"

    def call(self, op, *, wait_seconds=45, **fields):
        # This fixture's operations address its declared standalone workspace.
        return broker_request(self.port, {"op": op, "workspaceId": WORKSPACE, **fields}, timeout=wait_seconds)

    def documents(self):
        """The session's `open_docs` entries, by path."""
        return {f["path"]: f for f in ok(self.call("open_docs")).get("session", {}).get("files", [])}

    def tracked(self):
        """`Main.lean`'s `open_docs` entry, which the session must hold."""
        documents = self.documents()
        assert "Main.lean" in documents, f"open_docs tracks Main.lean: {sorted(documents)}"
        return documents["Main.lean"]


@contextmanager
def running_broker(tools, base, gate_operation):
    """Start the daemon, wait for its readiness receipt, and require acknowledged shutdown on exit."""
    worker_gate = gate_operation == "artifacts"
    toolchain = (tools.cwd / "lean-toolchain").read_text()
    write_project(base / "project", tools, worker_gate=worker_gate, source=SOURCE, toolchain=toolchain)
    bound_port = base / "bound-port"
    log_path = base / "daemon.log"
    port = None
    with log_path.open("w") as log:
        proc = processes.Owned(
            [
                str(tools.daemon),
                "--root",
                str(base / "project"),
                "--port",
                "0",
                "--bound-port-file",
                str(bound_port),
                "--workspace-id",
                WORKSPACE,
                "--lean-cmd",
                str(tools.lean),
                "--lean-plugin",
                str(tools.gate_plugin if worker_gate else tools.plugin),
                *gate_arguments(base, operation=gate_operation, worker_gate=worker_gate),
            ],
            cwd=tools.cwd,
            stdout=log,
            stderr=log,
            env=tools.env,
        )
        with (
            cleanup_on_exit(lambda: stop_standalone_broker(proc, port, log=log_path)),
            # Release a still-held gate before shutdown so a failed case does not wait for the gate timeout.
            cleanup_on_exit((base / "release").touch),
        ):

            def bound():
                if bound_port.is_file():
                    return True
                assert proc.poll() is None, f"daemon exited with {proc.poll()}\n{log_path.read_text()}"
                return False

            wait_until(bound, "broker listener", timeout=15, interval=0.01)
            port = int(read_pid_receipt(bound_port))
            assert 0 < port < 65536, port
            yield Broker(base, port, proc, gate_operation)


def store_handle(broker, version):
    return ok(
        broker.call("run_at", path="Main.lean", version=version, line=2, character=2, text="skip", storeHandle=True)
    )


@dataclass
class HeldSave:
    initial: dict
    seed: dict | None
    prior: dict
    spec: dict | None
    broker: Broker
    pending: object

    def finish(self):
        """Release the gate, return the held request's response, and keep it as evidence."""
        (self.broker.base / "release").touch()
        response = self.pending.result(timeout=GATE_WAIT_SECONDS)
        (self.broker.base / "response.json").write_text(json.dumps(response, indent=2) + "\n")
        return response


@contextmanager
def held_save(broker, op, *, seed=False, **fields):
    """Commit a prior checkpoint, then hold `op` at the gate with the gate receipt recorded."""
    initial = ok(broker.call("sync_file", path="Main.lean"))
    seeded = store_handle(broker, initial["version"]) if seed else None
    prior = checkpoint(ok(broker.call("save_olean", path="Main.lean")))
    (broker.base / "enabled").touch()
    receipt = broker.base / ("entered" if broker.gate_operation == "prepare-save" else "entered.json")
    with ThreadPoolExecutor(max_workers=1) as executor:
        pending = executor.submit(broker.call, op, path="Main.lean", **fields)

        def entered():
            if receipt.exists():
                return True
            assert broker.proc.poll() is None, f"daemon exited with {broker.proc.poll()}"
            assert not pending.done(), (
                f"held request finished before the gate: {pending.exception() or pending.result()}"
            )
            return False

        try:
            wait_until(entered, f"{broker.gate_operation} gate receipt", timeout=GATE_WAIT_SECONDS, interval=0.01)
            spec = json.loads(read_pid_receipt(receipt))["params"] if receipt.name == "entered.json" else None
            yield HeldSave(initial, seeded, prior, spec, broker, pending)
        finally:
            (broker.base / "release").touch()


def assert_reopens_at_version_one(broker):
    assert "Main.lean" not in broker.documents()
    # A fresh caller is free to reopen after closure.
    assert ok(broker.call("sync_file", path="Main.lean"))["version"] == 1


@pytest.mark.known_bug("T1-5 N2", "open_docs tracks Main.lean", on="windows")
@pytest.mark.parametrize("gate", ["artifacts", "prepare-save"])
def test_closing_save_reserves_its_document_and_finalizes_exactly(save_tools, tmp_path, loopback, gate):
    with running_broker(save_tools, tmp_path, gate) as broker:
        with held_save(broker, "close", seed=True, saveArtifacts=True, clientRequestId="closing-save") as held:
            if held.spec:
                assert all(path.is_file() for path in private_paths(held.spec)), held.spec
                assert all(path not in held.prior for path in private_paths(held.spec)), held.spec
            assert_checkpoint_unchanged(held.prior)
            handle = held.seed["handle"]
            version = held.initial["version"]
            conflicts = [
                ("update_file", {}),
                ("sync_file", {}),
                ("refresh_file", {}),
                ("close", {}),
                ("close", {"saveArtifacts": True}),
                ("save_olean", {}),
                # Raw broker positions are 0-based.
                ("hover", {"version": version, "line": 0, "character": 4}),
                ("run_with", {"handle": handle, "text": "skip"}),
                ("release", {"handle": handle}),
            ]
            for op, fields in conflicts:
                response = broker.call(op, path="Main.lean", wait_seconds=3, **fields)
                assert not response["ok"], (op, response)
                assert response["error"]["code"] == "contentModified", (op, response)
                assert response["error"]["data"]["reason"] == "documentClosing", (op, response)
            assert broker.tracked()["version"] == version
            # The reservation is per canonical document, not per workspace or save mutex.
            (broker.project / "Other.lean").write_bytes(b"def other : Nat := 42\n")
            ok(broker.call("sync_file", path="Other.lean", wait_seconds=10))
            response = held.finish()
        result = ok(response)
        assert result["closed"] is True, response
        assert_canonical_present(result["saved"])
        if held.spec:
            assert_private_cleaned(held.spec, broker.project)
        assert_reopens_at_version_one(broker)


@dataclass(frozen=True)
class Precommit:
    gate: str
    cancel: bool
    remove_c: bool
    code: str


PRECOMMIT_FAILURES = {
    "cancel-before-dispatch": Precommit("prepare-save", cancel=True, remove_c=False, code="requestCancelled"),
    "cancel-close": Precommit("artifacts", cancel=True, remove_c=False, code="requestCancelled"),
    "cancel-failed-close": Precommit("artifacts", cancel=True, remove_c=True, code="requestCancelled"),
    "failed-close": Precommit("artifacts", cancel=False, remove_c=True, code="internalError"),
}


@pytest.mark.known_bug("T1-5 N2", "open_docs tracks Main.lean", on="windows")
@pytest.mark.parametrize("case", PRECOMMIT_FAILURES.values(), ids=PRECOMMIT_FAILURES)
def test_precommit_failure_keeps_the_checkpoint_and_releases_the_document(save_tools, tmp_path, loopback, case):
    with running_broker(save_tools, tmp_path, case.gate) as broker:
        with held_save(broker, "close", seed=True, saveArtifacts=True, clientRequestId="closing-save") as held:
            # The gate holds preparation before the canonical commit.
            assert_checkpoint_unchanged(held.prior)
            if case.cancel:
                assert ok(broker.call("cancel", cancelRequestId="closing-save"))["cancelled"]
                if held.spec:
                    # Cancellation is cooperative: the held producer still owns its private artifacts.
                    with pytest.raises(TimeoutError):
                        held.pending.result(timeout=0.1)
                    assert all(path.is_file() for path in private_paths(held.spec)), held.spec
            if case.remove_c:
                Path(held.spec["cFile"]).unlink()
            response = held.finish()
        assert not response["ok"], response
        assert_no_error_receipts(response, "saved")
        assert response["error"]["code"] == case.code, response
        if case.remove_c and not case.cancel:
            # The removed worker artifact is reported as such, not as a generic failure.
            assert "no such file or directory" in response["error"]["message"], response
            assert "Main.c.candidate" in response["error"]["message"], response
        assert_checkpoint_unchanged(held.prior)
        if held.spec:
            assert_private_cleaned(held.spec, broker.project)
        # Precommit failure releases admission and retains the live document and its handle.
        assert broker.tracked()["checkpointed"] is True, response
        ok(broker.call("run_with", path="Main.lean", handle=held.seed["handle"], text="trivial"))
        (tmp_path / "enabled").unlink()
        ok(broker.call("close", path="Main.lean", saveArtifacts=True))
        assert_reopens_at_version_one(broker)


@dataclass(frozen=True)
class Replacement:
    gate: str
    close_first: bool
    rewrite: bool
    version: int
    reason: bool  # whether the refusal names `documentChanged`


# Identical text keeps its version across close and reopen; changed text never reuses an earlier one.
REPLACEMENTS = {
    "save-update": Replacement("artifacts", close_first=False, rewrite=True, version=2, reason=True),
    "save-reopen": Replacement("artifacts", close_first=True, rewrite=True, version=2, reason=False),
    "save-reopen-identical": Replacement("artifacts", close_first=True, rewrite=False, version=1, reason=False),
    "before-dispatch": Replacement("prepare-save", close_first=True, rewrite=False, version=1, reason=True),
}


@pytest.mark.known_bug("T1-5 N2", "open_docs tracks Main.lean", on="windows")
@pytest.mark.parametrize("case", REPLACEMENTS.values(), ids=REPLACEMENTS)
def test_replaced_document_refuses_the_old_save_and_keeps_its_state(save_tools, tmp_path, loopback, case):
    with running_broker(save_tools, tmp_path, case.gate) as broker:
        with held_save(broker, "save_olean") as held:
            if held.spec:
                assert all(path.is_file() for path in private_paths(held.spec)), held.spec
                assert all(path not in held.prior for path in private_paths(held.spec)), held.spec
            assert_checkpoint_unchanged(held.prior)
            if case.close_first:
                ok(broker.call("close", path="Main.lean"))
            if case.rewrite:
                broker.source.write_bytes(SOURCE.replace("11", "22").encode())
            update = ok(broker.call("update_file", path="Main.lean"))
            assert update["version"] == case.version, update
            # A fresh replacement context must survive refused old finalization.
            handle = store_handle(broker, update["version"])["handle"]
            assert broker.tracked()["checkpointed"] is False
            response = held.finish()
        assert not response["ok"] and response["error"]["code"] == "contentModified", response
        if case.reason:
            assert response["error"]["data"]["reason"] == "documentChanged", response
        # Closing a worker while its real artifact request is held can reject that request before it
        # reaches the broker's final document-basis check. The replacement state and checkpoint
        # assertions below cover either acceptance boundary.
        assert_no_error_receipts(response, "saved")
        assert_checkpoint_unchanged(held.prior)
        if case.gate == "prepare-save":
            assert not list(broker.project.rglob(".beam-publication-*")), "stale basis reached artifact preparation"
        current = broker.tracked()
        assert current and current["version"] == case.version and not current["checkpointed"], current
        assert ok(broker.call("run_with", path="Main.lean", handle=handle, text="trivial"))["success"]
        assert broker.source.read_bytes() == (SOURCE.replace("11", "22") if case.rewrite else SOURCE).encode()


def test_workspace_drop_refuses_the_held_closing_save(save_tools, tmp_path, loopback):
    with running_broker(save_tools, tmp_path, "artifacts") as broker:
        with held_save(broker, "close", saveArtifacts=True) as held:
            assert_checkpoint_unchanged(held.prior)
            ok(broker.call("drop_workspace"))
            response = held.finish()
        assert not response["ok"] and response["error"]["code"] == "contentModified", response
        assert_no_error_receipts(response, "saved", "closed")
        assert response["fileProgress"]["done"] is True, response
        assert_checkpoint_unchanged(held.prior)


def run_owner_case(tools, base, case, *, extra_env=None):
    """Run one `save-owner-test` case; its exit status is the verdict, so keep its output as evidence."""
    worker_gate = case in WORKER_GATED
    operation = "prepare-save" if case in HELPER_GATED else "artifacts"
    phase = "before-handler" if case == "late-private-completion" else "after-serialization"
    project = base / "project"
    source = ("module\npublic " if case.startswith("module-") else "") + SOURCE
    write_project(
        project, tools, worker_gate=worker_gate, source=source, toolchain=(tools.cwd / "lean-toolchain").read_text()
    )
    # `extra_env` is the fixture's own environment (its broker's temporary directory), not its children's.
    env = apply_overrides(dict(tools.env), extra_env or {})
    child_env = gate_arguments(
        base, operation=operation, worker_gate=worker_gate, phase=phase, fake_prepare=case in SYNTHETIC_REPLY
    )
    result = run(
        [
            str(tools.daemon),
            "--lean-cmd",
            str(tools.lean),
            "--lean-plugin",
            str(tools.gate_plugin if worker_gate else tools.plugin),
            *child_env,
            "save-owner-test",
            case,
            str(project),
            str(base),
        ],
        timeout=60,
        cwd=tools.cwd,
        env=env,
        scratch=base,
    )
    (base / "owner.log").write_text(f"{result.stdout}\n--- stderr ---\n{result.stderr}")
    assert result.returncode == 0, f"the owner fixture exits 0: {result.returncode}\n{result.stdout}\n{result.stderr}"
    # The fixture prints its receipt last.
    assert f"save owner ({case}): passed" in result.stdout, result


@pytest.mark.parametrize("case", REPLY_CASES)
def test_owner_keeps_checkpoint_under_completion_reply_faults(save_tools, tmp_path, case):
    run_owner_case(save_tools, tmp_path, case)


@pytest.mark.parametrize("case", [*WRITE_CASES, "uncertain-close"])
def test_owner_keeps_committed_receipt_under_uncertain_writes(save_tools, tmp_path, case):
    run_owner_case(save_tools, tmp_path, case)


@pytest.mark.parametrize("case", CANCEL_CASES)
def test_owner_settles_a_cancelled_prepared_save(save_tools, tmp_path, case):
    run_owner_case(save_tools, tmp_path, case)


@pytest.mark.parametrize("case", OWNER_LIFECYCLE_CASES)
def test_replaced_owner_cannot_finalize_into_its_replacement(save_tools, tmp_path, case):
    run_owner_case(save_tools, tmp_path, case)


@pytest.mark.parametrize("case", ["delayed-admission", "late-private-completion", "rejected-close"])
def test_owner_guards_closure_against_stale_admission_and_late_completion(save_tools, tmp_path, case):
    run_owner_case(save_tools, tmp_path, case)


@pytest.mark.on("posix")
def test_preparation_cleanup_failure_is_reported_without_losing_the_checkpoint(save_tools, tmp_path, unprivileged):
    # A real chmod-based removal failure needs an unprivileged account; root ignores the permission.
    helper_temporary = tmp_path / "helper-temporary"
    helper_temporary.mkdir()
    run_owner_case(
        save_tools,
        tmp_path,
        "preparation-cleanup-failure",
        extra_env={"TMPDIR": helper_temporary, "TMP": helper_temporary, "TEMP": helper_temporary},
    )
