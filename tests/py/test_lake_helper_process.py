# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Lake helper process lifetime: what the owner sees, and what is left running, per ending.

The helper under test is the `beam-daemon` of the staged checkout build, driven by `beam-lake-helper-client-fixture`
over a project whose Lake configuration spawns a descendant. The fixture is the owner: each
scenario fixes how the helper's operation ends (success, abrupt helper exit, request cancellation,
owner loss) and checks the owner's response and that the helper and its descendant are gone.
A second case fixes a helper whose cleanup fails, after a successful and after a failed operation.

Not owned here: the `HelperOutcomeTest` and process-job suites (Lean cases in `beam-fast-test`), and
cold-start, signal and MCP lifetimes through the installed launchers (integration).
"""

import json
import os
import subprocess
import sys
import time
from pathlib import Path

import pytest
from beam_test.host_skips import host_skip
from beam_test.json_wire import decode_json
from beam_test.pid_receipts import read_helper_pids
from beam_test.process_watchdog import process_is_running
from beam_test.test_env import prepare_execution_environment

pytestmark = pytest.mark.component

WAIT_SECONDS = 10
STOP_SECONDS = 5


def wait_for(predicate, label, seconds=WAIT_SECONDS):
    deadline = time.monotonic() + seconds
    while not predicate():
        assert time.monotonic() < deadline, label
        time.sleep(0.02)


def lake_string(path):
    return json.dumps(str(path), ensure_ascii=False)


def write_project(base, compiler, label, *, stall=True, abrupt=False):
    """A Lake project whose configuration prints, spawns a descendant, publishes PID receipts and may hold."""
    root = base / label
    root.mkdir()
    (root / "lean-toolchain").write_text(str(compiler) + "\n", encoding="utf-8")
    (root / "Main.lean").write_text("def answer : Nat := 42\n")
    # Publish complete PID receipts before either observer may cancel/kill the owner. In
    # particular, abrupt helper exit must not kill the descendant midway through publication.
    descendant = root / "descendant.py"
    descendant.write_text(
        "from pathlib import Path\nimport os,time\n"
        + "os.write(1, 'child stdout α'.encode('utf-8'))\n"
        + "os.write(2, 'child stderr β'.encode('utf-8'))\n"
        + f"pid_path = Path({str(root / 'descendant.pid')!r})\n"
        + "pending_pid = pid_path.with_suffix('.pid.tmp')\n"
        + "pending_pid.write_text(str(os.getpid()), encoding='ascii')\n"
        + "pending_pid.replace(pid_path)\n"
        + f"while not Path({str(root / 'release-descendant')!r}).exists():\n"
        + "    time.sleep(0.5)\n",
        encoding="utf-8",
    )
    (root / "lakefile.lean").write_text(
        "import Lake\nopen Lake DSL\nrun_cmd do\n"
        + '  (← IO.getStdout).putStr "helper stdout α"\n'
        + "  (← IO.getStdout).flush\n"
        + '  (← IO.getStderr).putStr "helper stderr β"\n'
        + "  (← IO.getStderr).flush\n"
        + '  Lean.logWarning "helper configuration warning"\n'
        + f"  IO.FS.writeFile {lake_string(root / 'helper.pid.tmp')} (toString (← IO.Process.getPID))\n"
        + f"  IO.FS.rename {lake_string(root / 'helper.pid.tmp')} {lake_string(root / 'helper.pid')}\n"
        + "  discard <| IO.Process.spawn {\n"
        + f"    cmd := {lake_string(sys.executable)}\n"
        + f"    args := #[{lake_string(descendant)}]\n"
        + "    stdin := .null, stdout := .inherit, stderr := .inherit\n  }\n"
        + f"  while !(← (System.FilePath.mk {lake_string(root / 'descendant.pid')}).pathExists) do IO.sleep 10\n"
        + (
            f"  while !(← (System.FilePath.mk {lake_string(root / 'release')}).pathExists) do IO.sleep 10\n"
            if stall
            else ""
        )
        + ("  (IO.Process.forceExit 23 : IO Unit)\n" if abrupt else "")
        + "package helper_lifetime_fixture\nlean_lib Main\n",
        encoding="utf-8",
    )
    return root


@pytest.fixture
def new_project(tmp_path, repo_sdk):
    """Create projects under `tmp_path`; at teardown release their latches so no fixture process outlives a failure."""
    roots = []

    def create(label, **options):
        roots.append(write_project(tmp_path, repo_sdk, label, **options))
        return roots[-1]

    yield create
    # Teardown runs after the case's assertions, so releasing here cannot satisfy a cleanup check.
    for root in roots:
        for name in ["release", "release-descendant"]:
            (root / name).touch()


@pytest.fixture
def helper(checkout_installation):
    """The `beam-daemon` of the staged checkout build: a helper refuses to run outside an installation."""
    record = decode_json((checkout_installation / "manifest.json").read_bytes())
    (target,) = record["components"]["targets"]
    return checkout_installation / target["daemon"]


@pytest.fixture
def owner(checkout_binary):
    """Start the fixture as owner of one helper; the fixture reaps it whatever the case does."""
    fixture = checkout_binary("beam-lake-helper-client-fixture")
    started = []

    def start(root, helper, *arguments, payload):
        stdout_path, stderr_path = root / "owner.out", root / "owner.err"
        # File capture avoids waiting on an unread, platform-sized stdout pipe buffer.
        with stdout_path.open("w") as stdout, stderr_path.open("w") as stderr:
            process = subprocess.Popen(
                [str(fixture), str(helper), "server-env", *arguments],
                stdin=subprocess.PIPE,
                stdout=stdout,
                stderr=stderr,
                text=True,
                env=prepare_execution_environment(root),
            )
        started.append(process)
        process.stdin.write(json.dumps(payload))
        process.stdin.close()
        return process

    yield start
    for process in started:
        if process.poll() is None:
            process.kill()
        process.wait(timeout=STOP_SECONDS)


def entered(root, process):
    """Both PID receipts, published by project code; fail early if the owner returned first."""
    pids = None

    def ready():
        nonlocal pids
        pids = read_helper_pids(root)
        if pids is not None:
            return True
        if process.poll() is not None:
            raise AssertionError(
                "helper fixture returned before project code: "
                + (root / "owner.out").read_text(encoding="utf-8")
                + (root / "owner.err").read_text(encoding="utf-8", errors="replace")
            )
        return False

    wait_for(ready, f"Lake helper did not enter {root}")
    return pids


def stopped(pids):
    for pid in pids:
        wait_for(
            lambda pid=pid: not process_is_running(pid), f"owned helper/descendant {pid} still running", STOP_SECONDS
        )


@pytest.mark.parametrize("scenario", ["success", "abrupt", "cancel", "parent-loss"])
def test_helper_and_descendant_stop_whatever_ends_the_operation(new_project, owner, helper, scenario):
    root = new_project("direct-" + scenario, stall=scenario not in ["success", "abrupt"], abrupt=scenario == "abrupt")
    cancelled = root / "cancel"
    process = owner(root, helper, *([str(cancelled)] if scenario == "cancel" else []), payload={"root": str(root)})
    pids = entered(root, process)
    if scenario == "cancel":
        cancelled.touch()
    elif scenario == "parent-loss":
        process.kill()
    process.wait(timeout=20)
    stdout_path, stderr_path = root / "owner.out", root / "owner.err"
    if scenario != "parent-loss":
        assert process.returncode == 0, stderr_path.read_text()
        response = decode_json(stdout_path.read_bytes())
        if scenario == "success":
            assert "result" in response, response
            output = stderr_path.read_text(encoding="utf-8")
            assert "helper stdout α" in output, output
            assert "helper stderr β" in output, output
            assert "helper configuration warning" in output, output
            assert "helper stdout" not in stdout_path.read_text(encoding="utf-8"), response
        elif scenario == "cancel":
            assert response["error"]["code"] == "requestCancelled", response
        else:
            assert response["error"]["code"] == "workerExited", response
            assert response["error"]["data"]["recovery"] == {"kind": "newHelper"}, response
    stopped(pids)


CLEANUP_RESPONSES = {
    "operation-succeeded": {"ok": True, "result": {"env": [], "moreServerArgs": []}},
    "operation-failed": {
        "ok": False,
        "error": {
            "code": "contentModified",
            "message": "fixture changed",
            "data": {"reason": "fixture", "snapshot": 42},
        },
    },
}


@pytest.mark.skipif(os.name != "posix", reason="the cleanup fault is a POSIX permission fault")
@pytest.mark.parametrize("response", CLEANUP_RESPONSES.values(), ids=CLEANUP_RESPONSES)
def test_failed_helper_cleanup_keeps_the_operations_own_response(
    tmp_path, owner, checkout_binary, capsys, request, response
):
    if os.geteuid() == 0:
        reason = "run as an unprivileged POSIX user"
        with capsys.disabled():
            host_skip("helper-cleanup-permissions", reason)
        pytest.skip(reason)
    root = tmp_path / "cleanup-receipt"
    root.mkdir()
    marker, receipt = root / "operation-finished", root / "job-receipt.json"
    # The fixture is its own helper: it answers the operation with `response`, then its cleanup is made to fail.
    fixture = checkout_binary("beam-lake-helper-client-fixture")

    def restore_protected_directory():
        # Restore only this fixture's obstacle so pytest's own temporary-directory cleanup works.
        if receipt.is_file():
            protected = Path(decode_json(receipt.read_bytes())["directory"])
            if protected.exists():
                protected.chmod(0o700)

    request.addfinalizer(restore_protected_directory)
    process = owner(root, fixture, payload={"response": response, "marker": str(marker), "receipt": str(receipt)})
    process.wait(timeout=10)
    assert process.returncode == 0, (root / "owner.err").read_text()
    assert marker.read_text() == "operation finished\n", "operation did not finish"
    failure = decode_json((root / "owner.out").read_bytes())
    assert failure["ok"] is False, failure
    assert failure["error"]["code"] == "internalError", failure
    data = failure["error"]["data"]
    assert data["reason"] == "helperCleanupFailed", failure
    assert data["operationResponse"] == response, failure
    assert "temporaryDirectory" in data["cleanup"], failure
    if response["ok"]:
        assert data["operationOutcome"] == {"status": "succeeded"}, failure
    else:
        assert data["operationOutcome"] == {"status": "failed", "error": response["error"]}, failure
    job = decode_json(receipt.read_bytes())
    stopped([job["pid"]])
    protected = Path(job["directory"])
    assert protected.name == "cleanup-denied" and protected.parent.name == "job"
    assert protected.parent.parent.parent == root / "tmp", protected
