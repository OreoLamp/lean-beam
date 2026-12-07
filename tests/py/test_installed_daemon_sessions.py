# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""A real foreground owner, its daemon and backends keep the session contract (C5, C2).

Each case runs the staged installation's `bin/lean-beam` on its own copy of one project and on an
explicit session directory under its `tmp_path`. A case asserts only process facts: whether the
owner, daemon, backends and an in-flight request still run, exit statuses, and the descriptor's
bytes. Before acting on a process it establishes that the process runs, so a daemon that never
started cannot pass.

The in-flight request is a `run-at` probe that marks itself running from inside Lean and then
holds until the case releases it or the request is cancelled.

Not owned here: the typed decisions and messages behind these facts (`cli.daemon-control.*`
pure, runtime and loopback cases, and `test_cli_process.py`); descriptor decoding (runtime
`typed-registry-reads`); sandboxed owners (`test_installed_sandbox.py`); remedy execution
(`test_installed_session_remedies.py`).
"""

import json
import os
import shutil
import signal
import stat
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path

import pytest
from beam_test.json_wire import decode_json
from beam_test.process_tree import Process, descendants, still_running

pytestmark = pytest.mark.integration

HOLD = """import Lean
open Lean Elab Command

/-- Hold the running request until `release` exists or the request is cancelled. -/
partial def holdUntil (release : System.FilePath) : CoreM Unit := do
  Core.checkInterrupted
  unless (← release.pathExists) do
    IO.sleep 20
    holdUntil release

/-- Mark the request as running from inside Lean, then hold it. -/
elab "hold_request " marker:str release:str : command => liftCoreM do
  IO.FS.writeFile marker.getString ""
  holdUntil release.getString

def anchor : Nat := 0
"""
# The empty line after the file's last newline (lines are 1-based).
PROBE_LINE = str(HOLD.count("\n") + 1)


@pytest.fixture(scope="module")
def selector(pytestconfig):
    return (pytestconfig.rootpath / "lean-toolchain").read_text(encoding="utf-8").strip()


@pytest.fixture(scope="module")
def template(tmp_path_factory, selector):
    """One project every case copies; it needs no build."""
    root = tmp_path_factory.mktemp("session-template") / "project"
    root.mkdir()
    (root / "lean-toolchain").write_text(selector + "\n", encoding="utf-8")
    (root / "lakefile.toml").write_text('name = "sessions"\n', encoding="utf-8")
    (root / "Hold.lean").write_text(HOLD, encoding="utf-8")
    return root


@pytest.fixture
def case(tmp_path, installed_runtime, template, selector):
    project = installed_runtime.project(tmp_path, toolchain=selector)
    shutil.copytree(template, project.root)
    return project


def cli(case, *args, wrapper=None):
    return [wrapper or case.wrapper, "--root", case.root, "--session-dir", case.session_dir, *args]


@dataclass
class HeldRequest:
    process: subprocess.Popen
    release: Path
    stdout_path: Path
    stderr_path: Path

    def evidence(self):
        return (self.stdout_path.read_bytes(), self.stderr_path.read_text(encoding="utf-8", errors="replace"))

    def finish(self, timeout=60):
        """Wait for the request to end; return its exit status and strictly decoded response."""
        status = self.process.wait(timeout=timeout)
        return status, decode_json(self.stdout_path.read_bytes())


@pytest.fixture
def held(case, tmp_path):
    """Start one `run-at` that holds inside Lean; it is released and reaped at the end of the case."""
    requests = []

    def start(name="held"):
        version = case.ok("update", "Hold.lean")["version"]
        marker, release = tmp_path / f"{name}.running", tmp_path / f"{name}.release"
        stdout_path, stderr_path = tmp_path / f"{name}.stdout", tmp_path / f"{name}.stderr"
        probe = f"hold_request {json.dumps(str(marker))} {json.dumps(str(release))}"
        with stdout_path.open("wb") as stdout, stderr_path.open("wb") as stderr:
            process = subprocess.Popen(
                cli(case, "run-at", "Hold.lean", str(version), PROBE_LINE, "0", probe),
                cwd=case.root,
                env=case.env,
                stdin=subprocess.DEVNULL,
                stdout=stdout,
                stderr=stderr,
                start_new_session=True,
            )
        request = HeldRequest(process, release, stdout_path, stderr_path)
        requests.append(request)
        deadline = time.monotonic() + 120
        while not marker.exists():
            assert process.poll() is None, ("held request ended before it ran", request.evidence())
            assert time.monotonic() < deadline, ("held request never ran", request.evidence())
            time.sleep(0.02)
        return request

    yield start
    for request in requests:
        request.release.touch()
        try:
            request.process.wait(timeout=30)
        finally:
            if request.process.poll() is None:
                request.process.kill()
                request.process.wait()


def descriptor(owner):
    return decode_json(owner.descriptor.read_bytes())


def daemon_of(owner):
    """The running daemon the owner published; it must be the owner's child."""
    daemon = Process.of(descriptor(owner)["pid"])
    assert daemon.parent() == owner.process.pid, (daemon, owner.process.pid)
    return daemon


def backends_of(daemon):
    found = descendants(daemon.pid)
    assert found, "the held request has no backend process below the daemon"
    return found


def mode(path):
    return stat.S_IMODE(path.stat().st_mode)


def assert_cancelled(request):
    status, response = request.finish()
    assert status != 0 and response["ok"] is False, (status, response, request.evidence())
    assert response["error"]["code"] == "requestCancelled", (response, request.evidence())


def assert_descriptor_outlives(path, processes, timeout=30):
    """The descriptor disappears, and never while one of `processes` still runs."""
    deadline = time.monotonic() + timeout
    while path.exists():
        assert time.monotonic() < deadline, ("descriptor was never removed", [p for p in processes if p.running()])
        time.sleep(0.005)
    running = [process for process in processes if process.running()]
    assert not running, ("descriptor removed while these still ran", running)


def await_lifecycle(path, lifecycle, timeout=10):
    deadline = time.monotonic() + timeout
    while True:
        data = path.read_bytes() if path.exists() else b""
        if data and decode_json(data).get("lifecycle") == lifecycle:
            return data
        assert time.monotonic() < deadline, ("descriptor never reached", lifecycle, data)
        time.sleep(0.01)


def test_readiness_receipt_names_the_published_generation(case):
    with case.owner() as owner:
        published = descriptor(owner)
        daemon = daemon_of(owner)
        assert owner.receipt["generation"] == published["daemonId"], (owner.receipt, published)
        assert owner.receipt["workspace"]["root"] == published["workspace"]["root"] == str(case.root.resolve())
        assert owner.receipt["session_dir"] == str(case.session_dir.resolve()), owner.receipt
        assert published["ownerPid"] == owner.process.pid, published
        modes = {
            "session directory": mode(case.session_dir),
            "descriptor": mode(owner.descriptor),
            "startup log": mode(case.session_dir / "beam-daemon-startup.log"),
        }
        assert modes == {"session directory": 0o700, "descriptor": 0o600, "startup log": 0o600}, modes
        status = case.ok("status")
        assert (status["state"], status["generation"]) == ("running", published["daemonId"]), status
        doctor = subprocess.run(
            cli(case, "doctor"), cwd=case.root, env=case.env, capture_output=True, text=True, timeout=60
        )
        assert doctor.returncode == 0, doctor
        assert {"daemon status: live", f"daemon pid: {daemon.pid}"} <= set(doctor.stdout.splitlines()), doctor.stdout


def test_a_second_command_attaches_while_a_request_is_in_flight(case, held):
    with case.owner():
        request = held()
        attached = subprocess.run(
            cli(case, "stats"), cwd=case.root, env=case.env, capture_output=True, text=True, timeout=60
        )
        assert attached.returncode == 0 and attached.stderr == "", attached
        assert request.process.poll() is None, request.evidence()
        request.release.touch()
        status, response = request.finish()
        assert status == 0 and response["ok"] is True, (status, response)


def test_a_refused_attach_for_another_configuration_leaves_the_session_and_request_running(
    case, held, second_installation
):
    with case.owner() as owner:
        daemon = daemon_of(owner)
        request = held()
        before = owner.descriptor.read_bytes()
        other = second_installation.root / "bin" / "lean-beam"
        refused = subprocess.run(
            cli(case, "stats", wrapper=other), cwd=case.root, env=case.env, capture_output=True, timeout=60
        )
        assert refused.returncode == 1, refused
        error = decode_json(refused.stdout)["error"]
        assert error["code"] == "setupError" and error["data"]["generation"] == descriptor(owner)["daemonId"], error
        assert owner.process.poll() is None and daemon.running(), owner.evidence()
        assert request.process.poll() is None, request.evidence()
        assert owner.descriptor.read_bytes() == before
        request.release.touch()
        status, response = request.finish()
        assert status == 0 and response["ok"] is True, (status, response)


def test_stop_cancels_the_request_and_reaps_before_removing_the_descriptor(case, held):
    with case.owner() as owner:
        first = descriptor(owner)["daemonId"]
        daemon = daemon_of(owner)
        request = held()
        processes = [daemon, *backends_of(daemon)]
        stopped = case.ok("stop", timeout=60)
        assert stopped["state"] == "stopping", stopped
        assert_descriptor_outlives(owner.descriptor, processes)
        assert owner.process.wait(timeout=30) == 0, owner.evidence()
        assert_cancelled(request)
    with case.owner() as owner:
        assert descriptor(owner)["daemonId"] != first


def test_an_owner_does_not_clear_a_session_whose_daemon_was_killed(case):
    with case.owner() as owner:
        daemon = daemon_of(owner)
        before = owner.descriptor.read_bytes()
        os.kill(daemon.pid, signal.SIGKILL)
        assert owner.process.wait(timeout=30) != 0, owner.evidence()
        assert owner.descriptor.read_bytes() == before


def test_a_paused_daemon_is_not_treated_as_dead(case):
    with case.owner() as owner:
        daemon = daemon_of(owner)
        before = owner.descriptor.read_bytes()
        os.kill(daemon.pid, signal.SIGSTOP)
        try:
            # The probe reaches a real socket that accepts but never answers.
            assert case.ok("status")["state"] == "unresponsive"
            assert owner.process.poll() is None and daemon.running(), owner.evidence()
            assert owner.descriptor.read_bytes() == before
        finally:
            os.kill(daemon.pid, signal.SIGCONT)
        assert case.ok("stats")


@pytest.mark.parametrize("daemon_fate", ["killed", "paused"])
def test_owner_cleanup_after_drain_began_reaps_the_daemon_and_backends(case, held, daemon_fate):
    """Killed: the daemon's abnormal exit leaves the exact `draining` fence for explicit recovery.

    Paused: the owner's forced termination reaps the daemon and its backends, and only then
    removes the descriptor.
    """
    with case.owner() as owner:
        daemon = daemon_of(owner)
        request = held()
        processes = [daemon, *backends_of(daemon)]
        # A paused daemon cannot finish the drain the interrupted owner starts.
        os.kill(daemon.pid, signal.SIGSTOP)
        owner.process.send_signal(signal.SIGINT)
        draining = await_lifecycle(owner.descriptor, "draining")
        if daemon_fate == "killed":
            os.kill(daemon.pid, signal.SIGKILL)
        else:
            assert_descriptor_outlives(owner.descriptor, processes, timeout=60)
        owner.process.wait(timeout=60)
        assert not still_running(processes, 10)
        if daemon_fate == "killed":
            assert owner.descriptor.read_bytes() == draining
        status, _response = request.finish()
        assert status != 0, request.evidence()


def test_owner_loss_stops_the_daemon_and_cancels_its_request(case, held):
    with case.owner() as owner:
        daemon = daemon_of(owner)
        request = held()
        before = owner.descriptor.read_bytes()
        owner.process.kill()
        owner.process.wait(timeout=10)
        assert not still_running([daemon], 30), "the daemon outlived its owner"
        assert_cancelled(request)
        assert owner.descriptor.read_bytes() == before


def test_an_owner_whose_generation_was_replaced_leaves_the_replacement_intact(case):
    with case.owner() as owner:
        daemon = daemon_of(owner)
        replacement = dict(descriptor(owner), daemonId="replacement-generation", capability="replacement-capability")
        staged = owner.descriptor.with_name("replacement.json")
        staged.write_text(json.dumps(replacement, separators=(",", ":")) + "\n", encoding="utf-8")
        expected = staged.read_bytes()
        os.replace(staged, owner.descriptor)
        owner.process.wait(timeout=30)
        assert not still_running([daemon], 30), "the replaced generation's daemon kept running"
        assert owner.descriptor.read_bytes() == expected


def test_removing_the_project_root_stops_the_session_without_recreating_it(case):
    with case.owner() as owner:
        daemon = daemon_of(owner)
        shutil.rmtree(case.root)
        assert not still_running([daemon], 30), "the daemon kept running without its root"
        assert owner.process.wait(timeout=30) == 0, owner.evidence()
        assert not case.root.exists()


def test_an_interrupted_request_leaves_the_daemon_serving(case, held):
    with case.owner() as owner:
        daemon = daemon_of(owner)
        request = held()
        before = owner.descriptor.read_bytes()
        request.process.send_signal(signal.SIGINT)
        status, response = request.finish()
        assert status == 130 and response["error"]["code"] == "requestCancelled", (status, response)
        assert daemon.running() and owner.descriptor.read_bytes() == before
        version = case.ok("update", "Hold.lean")["version"]
        probe = case.ok("run-at", "Hold.lean", str(version), PROBE_LINE, "0", "#check anchor")
        assert probe["success"] is True, probe
