# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import dataclasses
import json
import os

import psutil
import pytest
from beam_test import processes
from beam_test.installation import StagedInstallation
from beam_test.installed_project import InstalledProject, foreground_owner
from beam_test.polling import wait_until
from beam_test.scratch import write_placeholder_executable, write_stub_command
from beam_test.sdk import exe


def project(tmp_path, stdout, status):
    """Install a stand-in CLI wrapper that writes fixed stdout bytes and exits with `status`."""
    installation = tmp_path / "installation"
    reply = installation / "reply"
    reply.parent.mkdir(parents=True)
    reply.write_bytes(stdout)
    body = (
        f"import pathlib, sys\nsys.stdout.buffer.write(pathlib.Path({str(reply)!r}).read_bytes())\nsys.exit({status})\n"
    )
    case = InstalledProject(tmp_path / "case", installation, installation / "sdk/bin/lean", "fixture")
    case.wrapper = write_stub_command(installation / "bin", "lean-beam", body)
    case.root.mkdir(parents=True)
    return case


@pytest.mark.parametrize(
    ("stdout", "status", "expected"),
    [
        (b'{"ok":true,"result":{"label":"\xce\xb1"}}\n', 0, {"ok": True, "result": {"label": "α"}}),
        (b'{"ok":false,"error":{"code":"invalidParams"}}\n', 1, {"ok": False, "error": {"code": "invalidParams"}}),
    ],
)
def test_cli_reply_agrees_with_exit_status(spawn, tmp_path, stdout, status, expected):
    assert project(tmp_path, stdout, status).beam("status") == expected


@pytest.mark.parametrize(
    ("stdout", "status"),
    [
        # Invalid UTF-8 inside a JSON string; a lossy decode would accept U+FFFD.
        (b'{"ok":true,"result":{"label":"\xff"}}\n', 0),
        (b'{"ok":true,"result":{},"result":{}}\n', 0),
        (b'{"ok":true,"result":{}}\n', 1),
        (b'{"ok":false,"error":{}}\n', 0),
        (b'{"ok":1,"result":{}}\n', 0),
        (b'{"ok":true,"result":{},"error":{}}\n', 0),
    ],
)
def test_cli_reply_rejects_lossy_or_misaligned_output(spawn, tmp_path, stdout, status):
    with pytest.raises(AssertionError):
        project(tmp_path, stdout, status).beam("status")


def staged_tree(root, toolchains):
    """Write a stand-in installation whose manifest declares one runtime per toolchain."""
    targets = []
    for index, toolchain in enumerate(toolchains):
        target = {
            "toolchain": toolchain,
            "lean": f"runtime-{index}/bin/lean",
            "daemon": f"runtime-{index}/bin/beam-daemon",
            "plugin": f"runtime-{index}/lib/plugin.so",
        }
        for component in ("lean", "daemon", "plugin"):
            write_placeholder_executable(root / target[component])
        targets.append(target)
    for command in ("lean-beam", "lean-beam-mcp"):
        write_placeholder_executable(root / "bin" / exe(command))
    (root / "manifest.json").write_text(json.dumps({"components": {"targets": targets}}), encoding="utf-8")
    return root


def test_staged_installation_admits_each_selector_and_stays_immutable(tmp_path):
    root = staged_tree(tmp_path / "installation", ["repo-sdk", "save-sdk", "unselected-sdk"])
    staged = StagedInstallation.admit(str(root), ["repo-sdk", "save-sdk"])
    assert staged.root == root.resolve()
    assert dict(staged.lean_by_toolchain) == {
        "repo-sdk": root / "runtime-0/bin/lean",
        "save-sdk": root / "runtime-1/bin/lean",
    }
    with pytest.raises(dataclasses.FrozenInstanceError):
        staged.root = tmp_path
    with pytest.raises(TypeError):
        staged.lean_by_toolchain["other"] = root


def test_staged_installation_gives_each_case_its_own_project(tmp_path):
    staged = StagedInstallation.admit(str(staged_tree(tmp_path / "installation", ["save-sdk"])), ["save-sdk"])
    first = staged.project(tmp_path / "first", toolchain="save-sdk")
    second = staged.project(tmp_path / "second", toolchain="save-sdk")
    assert first.root != second.root and first.env["TMPDIR"] != second.env["TMPDIR"]
    assert first.lake == staged.root / f"runtime-0/bin/{exe('lake')}"
    assert first.toolchain == "save-sdk"


@pytest.mark.parametrize(
    ("damage", "selector", "message"),
    [
        pytest.param(
            lambda root: (root / f"bin/{exe('lean-beam-mcp')}").unlink(),
            "save-sdk",
            "Missing executable",
            id="missing-mcp",
        ),
        pytest.param(
            lambda root: (root / "runtime-0/lib/plugin.so").unlink(), "save-sdk", "Missing plugin", id="missing-plugin"
        ),
        pytest.param(lambda root: None, "absent-sdk", "must declare exactly one runtime", id="undeclared-selector"),
    ],
)
def test_staged_installation_refuses_an_incomplete_runtime(tmp_path, damage, selector, message):
    root = staged_tree(tmp_path / "installation", ["save-sdk"])
    damage(root)
    with pytest.raises(SystemExit, match=message):
        StagedInstallation.admit(str(root), [selector])


def test_staged_identity_requires_the_hashes_version_reports_print(tmp_path):
    root = staged_tree(tmp_path / "installation", ["save-sdk"])
    staged = StagedInstallation.admit(str(root), ["save-sdk"])
    manifest = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
    identity = {"payloadHash": "a" * 64, "sourceCommit": "b" * 40}
    (root / "manifest.json").write_text(json.dumps({**manifest, **identity}), encoding="utf-8")
    assert staged.read_staged_identity() == {**manifest, **identity}
    (root / "manifest.json").write_text(json.dumps({**manifest, **identity, "sourceCommit": "b" * 39}))
    with pytest.raises(AssertionError):
        staged.read_staged_identity()


def test_module_artifacts_are_exactly_one_modules_build_files(tmp_path):
    case = InstalledProject(tmp_path / "case", tmp_path / "installation", tmp_path / "sdk/bin/lean", "fixture")
    build = case.root / ".lake/build"
    owned = [build / "ir/W/A.c", build / "lib/lean/W/A.olean", build / "lib/lean/W/A.olean.hash"]
    others = [build / "lib/lean/W/AB.olean", build / "lib/lean/W/A/Sub.olean", build / "lib/lean/A.olean"]
    for path in owned + others:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"")
    assert case.module_artifacts("W.A") == sorted(owned)


SERVE = """\
import json, pathlib, signal, sys, time
import os
base = pathlib.Path(sys.argv[-1])
signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
if (base / "spawn-helper").exists():
    import subprocess
    helper = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
    (base / "helper.pid").write_text(str(helper.pid))
(base / "started").touch()
while not (base / "release").exists():
    time.sleep(0.01)
print(json.dumps({"ok": True, "result": {"state": "running"}}), flush=True)
while not (base / "stop").exists():
    time.sleep(0.01)
"""


def owner_command(tmp_path):
    case = project(tmp_path, b"", 0)
    case.wrapper = write_stub_command(tmp_path / "installation/bin", "lean-beam", SERVE)
    return case, [*case.cli_argv("serve"), tmp_path]


def test_an_owner_yielded_before_readiness_is_stopped_once_ready(spawn, tmp_path):
    """*Catches* an owner that waits for readiness anyway, or is never stopped after it."""
    case, command = owner_command(tmp_path)
    stops = []

    def stop(owner):
        stops.append(owner.receipt)
        (tmp_path / "stop").touch()

    logs = tmp_path / "owner"
    with foreground_owner(
        command, session_dir=case.session_dir, cwd=tmp_path, env=case.env, logs=logs, stop=stop, wait_ready=False
    ) as owner:
        wait_until((tmp_path / "started").exists, "serve to start", timeout=30)
        owner.require_waiting()
        assert owner.receipt is None
        (tmp_path / "release").touch()
        assert owner.ready(timeout=30) == {"state": "running"} == owner.receipt
    assert stops == [{"state": "running"}] and owner.process.returncode == 0


def test_an_owner_that_never_became_ready_is_terminated_not_stopped(spawn, tmp_path):
    case, command = owner_command(tmp_path)
    logs = tmp_path / "owner"
    with foreground_owner(
        command, session_dir=case.session_dir, cwd=tmp_path, env=case.env, logs=logs, stop=None, wait_ready=False
    ) as owner:
        wait_until((tmp_path / "started").exists, "serve to start", timeout=30)
        owner.require_waiting()
    # Windows `TerminateProcess` exits 1 without running the owner's SIGTERM handler.
    assert owner.receipt is None and owner.process.returncode == (1 if os.name == "nt" else 143)


def test_an_owner_whose_stop_fails_still_has_its_descendants_reaped(spawn, tmp_path, monkeypatch):
    """*Catches* a teardown that re-raises the stop failure before reaping the owner's processes."""
    monkeypatch.setattr(processes, "SETTLE_SECONDS", 0.5)
    case, command = owner_command(tmp_path)
    (tmp_path / "spawn-helper").touch()
    (tmp_path / "release").touch()

    def stop(owner):
        raise RuntimeError("stop refused")

    with (
        pytest.raises(RuntimeError, match="stop refused") as raised,
        foreground_owner(
            command, session_dir=case.session_dir, cwd=tmp_path, env=case.env, logs=tmp_path / "owner", stop=stop
        ),
    ):
        pass
    # Killed and reaped, so not even a zombie remains.
    assert not psutil.pid_exists(int((tmp_path / "helper.pid").read_text()))
    assert any("owner left processes running; killed them" in note for note in raised.value.__notes__), raised.value
