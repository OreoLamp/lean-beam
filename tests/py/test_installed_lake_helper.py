# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Installed CLI and MCP Lake loading follow their owner and request (C11).

Each project's own Lake configuration publishes the real helper's PID, starts a descendant that
publishes its own, and holds until the case releases it. Every case requires both processes gone
afterwards; the descendant is never released, so only Beam's cleanup can stop it.

Not owned here: direct helper outcomes, abrupt exit and cleanup receipts (component
`test_lake_helper_process.py`, runtime `broker.lake-helper.*`); other signals during owner
acquisition (component `test_cli_signals.py`); waiting-reminder cadence
(`cli.presentation.wait-reminders`); oversized frames (`broker.daemon.request-rejection`); legacy
vs. modern notification rendering (`mcp.progress-notification`, `mcp.tool-status-notification`).
"""

import json
import signal
import subprocess
import sys
import time
from contextlib import contextmanager

import pytest
from beam_test.cleanup import cleanup_on_exit, run_cleanup
from beam_test.json_wire import decode_json, same_json_scalar
from beam_test.mcp_scenarios import modern_request, with_modern_metadata
from beam_test.mcp_text import extract_tool_text
from beam_test.pid_receipts import read_helper_pids
from beam_test.process_tree import Process, still_running

# The descendant inherits the helper's real pipes and writes without a newline, so these arrive
# only if Beam forwards raw output while Lake is still loading. `run_cmd`'s own Lean streams are
# captured by Lake until the command completes.
CHILD_OUTPUT = ("child stdout α", "child stderr β")

DESCENDANT = """\
import os, sys, time
from pathlib import Path
os.write(1, "child stdout α".encode())
os.write(2, "child stderr β".encode())
root = Path(sys.argv[1])
pending = root / "descendant.pid.tmp"
pending.write_text(str(os.getpid()), encoding="ascii")
pending.replace(root / "descendant.pid")
while not (root / "release-descendant").exists():
    time.sleep(0.5)
"""


def wait_until(predicate, label, seconds=60, evidence=lambda: None):
    deadline = time.monotonic() + seconds
    while not predicate():
        assert time.monotonic() < deadline, (label, evidence())
        time.sleep(0.05)


def lean_string(value):
    return json.dumps(str(value), ensure_ascii=False)


def write_held_project(project, *, dependency=None):
    """A project whose Lake configuration publishes PID receipts and holds until `release`."""
    root = project.root
    receipt, pending = root / "helper.pid", root / "helper.pid.tmp"
    lakefile = (
        "import Lake\nopen Lake DSL\nrun_cmd do\n"
        '  (← IO.getStdout).putStr "helper stdout α"\n'
        '  (← IO.getStderr).putStr "helper stderr β"\n'
        '  Lean.logWarning "helper configuration warning"\n'
        f"  IO.FS.writeFile {lean_string(pending)} (toString (← IO.Process.getPID))\n"
        f"  IO.FS.rename {lean_string(pending)} {lean_string(receipt)}\n"
        "  discard <| IO.Process.spawn {\n"
        f"    cmd := {lean_string(sys.executable)}\n"
        f"    args := #[{lean_string(root / 'descendant.py')}, {lean_string(root)}]\n"
        "    stdin := .null, stdout := .inherit, stderr := .inherit\n  }\n"
        f"  while !(← (System.FilePath.mk {lean_string(root / 'descendant.pid')}).pathExists) do IO.sleep 10\n"
        f"  while !(← (System.FilePath.mk {lean_string(root / 'release')}).pathExists) do IO.sleep 10\n"
        "package helper_lifetime_fixture\nlean_lib Main\n"
    )
    if dependency is not None:
        lakefile += f'require fixture_dep from git {lean_string(dependency)} @ "HEAD"\n'
    project.write(
        {
            "lean-toolchain": project.toolchain + "\n",
            "Main.lean": "def answer : Nat := 42\n",
            "descendant.py": DESCENDANT,
            "lakefile.lean": lakefile,
        }
    )


def local_git_dependency(base, env):
    dependency = base / "dependency-source"
    dependency.mkdir()
    (dependency / "lakefile.toml").write_text('name = "fixture_dep"\n', encoding="utf-8")
    identity = [
        *("-c", "user.name=Beam Fixture", "-c", "user.email=fixture@example.invalid"),
        *("-c", "commit.gpgsign=false"),
    ]
    for arguments in (["init", "--quiet"], ["add", "lakefile.toml"], [*identity, "commit", "--quiet", "-m", "fixture"]):
        subprocess.run(["git", *arguments], cwd=dependency, env=env, check=True, capture_output=True, timeout=30)
    return dependency


class HeldLoad:
    def __init__(self, root):
        self.root = root
        self.processes = []

    def entered(self, require_waiting):
        """Wait for both receipts while the requester still waits; identify both processes."""
        pids = None

        def published():
            nonlocal pids
            require_waiting()
            pids = read_helper_pids(self.root)
            return pids is not None

        wait_until(published, f"Lake helper did not enter the held configuration in {self.root}")
        self.processes = [Process.of(pid) for pid in pids]

    def release(self):
        (self.root / "release").touch()

    def unlatch(self):
        for name in ("release", "release-descendant"):
            (self.root / name).touch()

    def require_stopped(self, when, seconds=10):
        survivors = still_running(self.processes, seconds)
        assert not survivors, (f"Lake helper or descendant still running {when}", survivors)


@contextmanager
def held_load(root):
    """Require the helper and descendant gone on exit; kill and report any survivor.

    After a failure both latches are released first, so a helper that never published its
    receipts cannot hold the host either.
    """
    load = HeldLoad(root)

    def settle():
        survivors = still_running(load.processes, 10)
        for survivor in survivors:
            survivor.kill()
        assert not survivors, ("Lake helper or descendant outlived its request; killed them", survivors)

    try:
        yield load
    except BaseException as error:
        run_cleanup(load.unlatch, error)
        run_cleanup(settle, error)
        raise
    assert load.processes, "the case never identified the held helper and its descendant"
    settle()


class ColdServe:
    def __init__(self, process, logs):
        self.process = process
        self.stdout_path, self.stderr_path = logs / "owner.stdout", logs / "owner.stderr"

    def stderr(self):
        return self.stderr_path.read_text(encoding="utf-8", errors="replace")

    def require_waiting(self):
        status = self.process.poll()
        assert status is None, ("serve exited during the held load", status, self.stderr())
        assert self.stdout_path.stat().st_size == 0, ("serve was ready during the held load", self.stderr())

    def ready(self):
        wait_until(
            lambda: self.stdout_path.read_bytes().endswith(b"\n") or self.process.poll() is not None,
            "serve readiness after release",
            evidence=self.stderr,
        )
        line = self.stdout_path.read_bytes()
        assert line.endswith(b"\n"), ("serve exited before readiness", self.process.returncode, line, self.stderr())
        receipt = decode_json(line)
        assert receipt["ok"] is True and receipt["result"]["state"] == "running", (receipt, self.stderr())
        return receipt["result"]


@contextmanager
def cold_serve(project):
    logs = project.root.parent / "owner"
    logs.mkdir()
    command = [project.wrapper, "--root", project.root, "--session-dir", project.session_dir, "serve"]
    with (logs / "owner.stdout").open("wb") as stdout, (logs / "owner.stderr").open("wb") as stderr:
        process = subprocess.Popen(
            command,
            cwd=project.root,
            env=project.env,
            stdin=subprocess.DEVNULL,
            stdout=stdout,
            stderr=stderr,
            start_new_session=True,
        )

    def reap():
        if process.poll() is None:
            process.kill()
        process.wait(timeout=10)

    with cleanup_on_exit(reap):
        yield ColdServe(process, logs)


def release_and_stop(project, load, owner):
    load.release()
    owner.ready()
    # The completed load must already have stopped its helper and descendant, not `stop`.
    load.require_stopped("at readiness after a completed load", seconds=0)
    stopped = project.ok("stop", timeout=30)
    assert stopped["state"] == "stopping" and stopped["changed"] is True and "warning" not in stopped, stopped
    assert owner.process.wait(timeout=30) == 0, owner.stderr()
    assert "forcing daemon termination" not in owner.stderr(), "stop must let the daemon exit gracefully"


@pytest.mark.integration
def test_cold_serve_streams_lake_output_and_stops_its_helpers(installed_runtime, tmp_path, repo_selector):
    """*Catches* buffered helper output, a filter that hides Lake's progress, or a forced stop."""
    project = installed_runtime.project(tmp_path, toolchain=repo_selector)
    write_held_project(project, dependency=local_git_dependency(tmp_path, project.env))
    with held_load(project.root) as load, cold_serve(project) as owner:
        load.entered(owner.require_waiting)
        # Both child streams reach the CLI's stderr concurrently, so their bytes may interleave.
        wait_until(
            lambda: owner.require_waiting() or all(mark in owner.stderr() for mark in "αβ"),
            "raw child output on stderr before readiness",
            evidence=owner.stderr,
        )
        assert "beam: loading Lake workspace configuration..." in owner.stderr()
        release_and_stop(project, load, owner)
        lines = owner.stderr().splitlines()
        assert (project.root / ".lake/packages/fixture_dep/.git").is_dir(), "the local dependency was not cloned"
        assert any(line.startswith("info:") and "fixture_dep" in line for line in lines), lines
        assert any("helper configuration warning" in line for line in lines), lines
        assert not any(line.startswith("trace:") for line in lines), lines


@pytest.mark.integration
@pytest.mark.parametrize("loss", ["interrupt", "owner-kill"])
def test_a_lost_cold_serve_stops_its_helpers(installed_runtime, tmp_path, repo_selector, loss):
    """*Catches* an interrupt that leaves the load running or the session needing recovery, and an
    owner loss that orphans the helper or its descendant."""
    project = installed_runtime.project(tmp_path, toolchain=repo_selector)
    write_held_project(project)
    with held_load(project.root) as load, cold_serve(project) as owner:
        load.entered(owner.require_waiting)
        if loss == "owner-kill":
            owner.process.kill()
            owner.process.wait(timeout=10)
            return
        owner.process.send_signal(signal.SIGINT)
        assert owner.process.wait(timeout=30) == 130, owner.stderr()
        response = decode_json(owner.stdout_path.read_bytes())
        assert response["ok"] is False and response["error"]["code"] == "requestCancelled", response
        stderr = owner.stderr()
        assert "uncaught exception:" not in stderr and "forcing daemon termination" not in stderr, stderr
    assert project.ok("status")["state"] == "absent", "a handled interrupt must not need manual recovery"


@pytest.mark.integration
@pytest.mark.parametrize("ending", ["eof", "cancel-drop"])
def test_mcp_lake_load_ends_with_its_request(installed_runtime, tmp_path, repo_selector, ending):
    """*Catches* helper output withheld from `lake.output` until completion, a cancellation that
    does not reach the Lake helper while the server stays open, and EOF that orphans it."""
    project = installed_runtime.project(tmp_path, toolchain=repo_selector)
    write_held_project(project)
    workspace = {"root": str(project.root)}
    with held_load(project.root) as load, installed_runtime.mcp(cwd=tmp_path, timeout=10, label=ending) as client:
        modern_request(client, "server/discover")
        arguments = {"workspace": workspace, "path": "Main.lean"}
        request = client.send_request(
            "tools/call", with_modern_metadata({"name": "lean_sync", "arguments": arguments}, log_level="info")
        )

        def require_waiting():
            assert client.proc.poll() is None, client.diagnostic_context()
            assert not client.response_ready(request), client.diagnostic_context()

        def child_output_notified():
            require_waiting()
            streams = {"stdout": "", "stderr": ""}
            for notification in client.notifications:
                params = notification.get("params", {})
                data = params.get("data", {})
                if params.get("logger") == "lake.output" and same_json_scalar(data.get("requestId"), request):
                    assert data.get("tool") == "lean_sync", data
                    streams[data["source"]] += data["text"]
            return CHILD_OUTPUT[0] in streams["stdout"] and CHILD_OUTPUT[1] in streams["stderr"]

        load.entered(require_waiting)
        client.wait_for(child_output_notified, deadline=time.monotonic() + 30, label="lake.output notifications")
        if ending == "cancel-drop":
            client.notify("notifications/cancelled", {"requestId": request})
            drop = {"name": "lean_drop_workspace", "arguments": {"workspace": workspace}}
            dropped = modern_request(client, "tools/call", drop)
            assert extract_tool_text(dropped["result"], "workspace drop") == "dropped: true", dropped
            # The drop does not wait for the helper to settle, so check before EOF could stop it.
            load.require_stopped("after cancel and drop, with the server still open")
        client.finish(unanswered=(request,))


@pytest.mark.slow
def test_a_lake_configuration_hold_outlives_the_old_deadline(installed_runtime, tmp_path, repo_selector):
    """No deadline remains in `LakeHelper.lean`; this guards against reintroducing the old 30 s one.

    Cold `serve` and save preparation share `LakeHelperJob.runRequest`, so one hold covers both.
    """
    project = installed_runtime.project(tmp_path, toolchain=repo_selector)
    write_held_project(project)
    with held_load(project.root) as load, cold_serve(project) as owner:
        load.entered(owner.require_waiting)
        until = time.monotonic() + 31
        while time.monotonic() < until:
            owner.require_waiting()
            time.sleep(0.5)
        assert all(process.running() for process in load.processes), "the held helper stopped before release"
        release_and_stop(project, load, owner)
