# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import dataclasses
import json

import pytest
from beam_test.installed_project import InstalledProject, StagedInstallation

pytestmark = pytest.mark.unit


def project(tmp_path, stdout, status):
    """Install a stand-in CLI wrapper that writes fixed stdout bytes and exits with `status`."""
    installation = tmp_path / "installation"
    wrapper = installation / "bin/lean-beam"
    wrapper.parent.mkdir(parents=True)
    (installation / "reply").write_bytes(stdout)
    wrapper.write_text(f'#!/bin/sh\ncat "{installation / "reply"}"\nexit {status}\n', encoding="utf-8")
    wrapper.chmod(0o755)
    case = InstalledProject(tmp_path / "case", installation, installation / "sdk/bin/lean", "fixture")
    case.root.mkdir(parents=True)
    return case


@pytest.mark.parametrize(
    ("stdout", "status", "expected"),
    [
        (b'{"ok":true,"result":{"label":"\xce\xb1"}}\n', 0, {"ok": True, "result": {"label": "α"}}),
        (b'{"ok":false,"error":{"code":"invalidParams"}}\n', 1, {"ok": False, "error": {"code": "invalidParams"}}),
    ],
)
def test_cli_reply_agrees_with_exit_status(tmp_path, stdout, status, expected):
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
def test_cli_reply_rejects_lossy_or_misaligned_output(tmp_path, stdout, status):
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
            path = root / target[component]
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("#!/bin/sh\n", encoding="utf-8")
            path.chmod(0o755)
        targets.append(target)
    for command in ("lean-beam", "lean-beam-mcp"):
        (root / "bin" / command).parent.mkdir(parents=True, exist_ok=True)
        (root / "bin" / command).write_text("#!/bin/sh\n", encoding="utf-8")
        (root / "bin" / command).chmod(0o755)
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
    assert first.lake == staged.root / "runtime-0/bin/lake"
    assert first.toolchain == "save-sdk"


@pytest.mark.parametrize(
    ("damage", "selector", "message"),
    [
        pytest.param(
            lambda root: (root / "bin/lean-beam-mcp").unlink(), "save-sdk", "Missing executable", id="missing-mcp"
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
