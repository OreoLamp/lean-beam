# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Session ownership holds across PID namespaces, as in an agent's sandbox (C5).

The owner runs inside one `bwrap` PID namespace and every client command in a fresh one, so the
descriptor's recorded PIDs name nothing a client can see. Ownership is the holder's inherited pipe:
the session works while the holder is alive, even paused, and ends when the holder dies. The
holder's namespace outlives the holder, so the daemon must stop on pipe EOF rather than be killed
with its namespace.

Not owned here: the same lifecycle without namespaces (`test_installed_daemon_sessions.py`) and
the typed recovery decisions (`cli.daemon-control.*`).
"""

import os
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

import pytest
from beam_test.host_skips import host_skip
from beam_test.installed_project import foreground_owner
from beam_test.json_wire import decode_json
from beam_test.process_tree import descendants, still_running
from beam_test.process_watchdog import run_json_command

pytestmark = pytest.mark.integration

NAMESPACE = ["--new-session", "--die-with-parent", "--ro-bind", "/", "/", "--dev-bind", "/dev", "/dev"]
NAMESPACE += ["--proc", "/proc", "--unshare-pid"]
# Keep the namespace after the owner exits, until the case releases it, and exit with the owner's status.
HOLDER = (
    '"$@" & owner=$!; wait "$owner"; status=$?; while [ ! -e "$BEAM_TEST_RELEASE" ]; do sleep 0.05; done; exit $status'
)
LEASE_NAMES = ("*.lease", "*.revoked", "*retir*")


@pytest.fixture
def bwrap(capsys):
    """The `bwrap` executable on a host that permits PID namespaces, or a recorded host skip."""
    path = shutil.which("bwrap") if sys.platform == "linux" else None
    reason = "install bubblewrap (bwrap) on Linux and put it on PATH"
    if path is not None:
        probe = subprocess.run([path, *NAMESPACE, "--", "/bin/true"], capture_output=True, text=True, timeout=30)
        if probe.returncode == 0:
            return path
        reason = f"run on a Linux host that permits bwrap PID namespaces ({probe.stderr.strip()})"
    with capsys.disabled():
        host_skip("sandbox-namespaces", reason)
    pytest.skip(reason)


@pytest.fixture
def case(tmp_path, installed_runtime, pytestconfig):
    selector = (pytestconfig.rootpath / "lean-toolchain").read_text(encoding="utf-8").strip()
    project = installed_runtime.project(tmp_path, toolchain=selector)
    project.write({"lean-toolchain": selector + "\n", "lakefile.toml": 'name = "sandboxed"\n'})
    return project


def contained(bwrap, case, *argv):
    """Run `argv` in its own PID namespace, with only the case's directory writable."""
    base = str(case.root.parent)
    return [bwrap, *NAMESPACE, "--bind", base, base, "--chdir", str(case.root), "--", *argv]


def client(bwrap, case, *args):
    """One CLI command in a fresh PID namespace: its exit status and strictly decoded response."""
    argv = contained(bwrap, case, case.wrapper, "--root", case.root, "--session-dir", case.session_dir, *args)
    result, response = run_json_command(argv, cwd=case.root, env=case.env, timeout=60, scratch=case.env["TMPDIR"])
    return result.returncode, response


def executable(process):
    try:
        return Path(os.readlink(f"/proc/{process.pid}/exe")).name
    except FileNotFoundError:
        return None


def contained_process(owner, name):
    """The one running process named `name` inside the owner's namespace, by its host PID."""
    (found,) = [process for process in descendants(owner.process.pid) if executable(process) == name]
    return found


def lease_artifacts(case):
    return sorted(str(path) for pattern in LEASE_NAMES for path in case.session_dir.rglob(pattern))


@pytest.fixture
def sandboxed_owner(bwrap, case, tmp_path):
    release = tmp_path / "release-namespace"
    serve = [case.wrapper, "--root", case.root, "--session-dir", case.session_dir, "serve"]

    def stop(_owner):
        try:
            status, response = client(bwrap, case, "stop")
            assert status == 0, response
        finally:
            release.touch()

    with foreground_owner(
        contained(bwrap, case, "/bin/sh", "-c", HOLDER, "holder", *serve),
        session_dir=case.session_dir,
        cwd=case.root,
        env=dict(case.env, BEAM_TEST_RELEASE=str(release)),
        logs=tmp_path / "owner",
        stop=stop,
    ) as owner:
        yield owner, release


def test_a_client_in_another_namespace_attaches_to_the_owners_session(bwrap, case, sandboxed_owner):
    owner, _ = sandboxed_owner
    assert contained_process(owner, "beam-cli").running()
    status, response = client(bwrap, case, "stats")
    assert status == 0 and response["ok"] is True, response


def test_a_paused_holder_keeps_the_session_usable(bwrap, case, sandboxed_owner):
    owner, _ = sandboxed_owner
    holder = contained_process(owner, "beam-cli")
    os.kill(holder.pid, signal.SIGSTOP)
    try:
        # Longer than the owner's own poll; nothing renews ownership while the holder is stopped.
        time.sleep(3)
        status, response = client(bwrap, case, "stats")
        assert status == 0 and response["ok"] is True, response
    finally:
        os.kill(holder.pid, signal.SIGCONT)
    assert lease_artifacts(case) == []


def test_killing_the_holder_stops_the_daemon_and_leaves_a_dead_endpoint_incident(bwrap, case, sandboxed_owner):
    owner, release = sandboxed_owner
    holder = contained_process(owner, "beam-cli")
    daemon = contained_process(owner, "beam-daemon")
    generation = decode_json(owner.descriptor.read_bytes())["daemonId"]
    os.kill(holder.pid, signal.SIGKILL)
    assert not still_running([daemon], 30), "the daemon outlived its holder"
    assert owner.process.poll() is None, "the holder's namespace ended with it"
    status, response = client(bwrap, case, "stats")
    assert status != 0 and response["error"]["data"]["generation"] == generation, response
    incidents = [decode_json(path.read_bytes()) for path in case.session_dir.rglob("daemon-failures/*.json")]
    assert [(incident["kind"], incident["registry"]["daemonId"]) for incident in incidents] == [
        ("brokerTransportFailure", generation)
    ], incidents
    assert lease_artifacts(case) == []
    release.touch()
    assert owner.process.wait(timeout=30) != 0, owner.evidence()
