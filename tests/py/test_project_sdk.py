# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Project SDK binding stays independent of the ambient build SDK; no Lean subprocesses."""

import os
import subprocess
from pathlib import Path

import pytest
from beam_test.test_env import prepare_construction_environment

pytestmark = pytest.mark.unit
ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "tests/lib/project-sdk.sh"


def read_receipt(path):
    if not path.exists():
        return None
    cwd, override, *args = path.read_text(encoding="utf-8").splitlines()
    return {"cwd": cwd, "args": args, "override": None if override == "<unset>" else override}


def check_binding(tmp_path, *, selection_status=0, marker=True, executable=True, tool="lake", alias_project=False):
    project = tmp_path / "project with spaces"
    project.mkdir()
    if alias_project:
        alias = tmp_path / "project alias"
        alias.symlink_to(project, target_is_directory=True)
        project = alias
    if marker:
        (project / "lean-toolchain").write_text("fixture-sdk\n", encoding="utf-8")
    oracle = tmp_path / "project SDK" / tool
    oracle.parent.mkdir()
    oracle.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    oracle.chmod(0o755 if executable else 0o644)
    ambient = tmp_path / "ambient-bin"
    ambient.mkdir()
    (ambient / tool).write_text("#!/bin/sh\nexit 99\n", encoding="utf-8")
    (ambient / tool).chmod(0o755)
    elan = ambient / "elan"
    receipt = tmp_path / "selection"
    # Record the physical working directory, any inherited override, and the arguments.
    elan.write_text(
        "#!/bin/sh\n"
        '{ pwd -P; printf \'%s\\n\' "${ELAN_TOOLCHAIN-<unset>}" "$@"; } > "$SDK_RECEIPT"\n'
        "printf '%s\\n' \"$SDK_ORACLE\"\n"
        'exit "$SDK_STATUS"\n',
        encoding="utf-8",
    )
    elan.chmod(0o755)
    env = prepare_construction_environment(
        tmp_path / "child environment",
        overrides={
            "PATH": str(ambient) + os.pathsep + os.environ["PATH"],
            "ELAN_TOOLCHAIN": "ambient-build-sdk",
            "SDK_ORACLE": str(oracle),
            "SDK_RECEIPT": str(receipt),
            "SDK_STATUS": str(selection_status),
        },
    )
    result = subprocess.run(
        [
            "bash",
            "-c",
            'set -eu; . "$1"; beam_test_project_command "$2" "$3"; [ "$ELAN_TOOLCHAIN" = ambient-build-sdk ]',
            "binding-test",
            str(HELPER),
            str(project),
            tool,
        ],
        check=False,
        cwd=ROOT,
        env=env,
        text=True,
        capture_output=True,
        timeout=5,
    )
    return result, read_receipt(receipt), str(oracle), str(project.resolve())


@pytest.mark.parametrize("tool", ["lean", "lake"])
def test_project_context_wins_over_path_and_inherited_override(tool, tmp_path):
    result, receipt, oracle, project = check_binding(tmp_path, tool=tool)
    assert result.returncode == 0, result.stderr
    assert result.stdout == oracle + "\n"
    assert receipt == {"cwd": project, "args": ["which", tool], "override": None}


@pytest.mark.skipif(os.name != "posix", reason="fixture uses a directory symlink")
def test_project_alias_selects_the_same_physical_context(tmp_path):
    result, receipt, oracle, project = check_binding(tmp_path, alias_project=True)
    assert result.returncode == 0, result.stderr
    assert result.stdout == oracle + "\n"
    assert receipt == {"cwd": project, "args": ["which", "lake"], "override": None}


def test_selection_failure_does_not_fall_back_or_emit_partial_path(tmp_path):
    result, receipt, _, _ = check_binding(tmp_path, selection_status=23)
    assert result.returncode == 23
    assert result.stdout == ""
    assert receipt is not None


def test_missing_selector_fails_before_selection(tmp_path):
    result, receipt, _, _ = check_binding(tmp_path, marker=False)
    assert result.returncode != 0
    assert "readable lean-toolchain" in result.stderr
    assert receipt is None


def test_nonexecutable_selected_tool_is_an_error(tmp_path):
    result, _, _, _ = check_binding(tmp_path, executable=False)
    assert result.returncode != 0
    assert "not executable" in result.stderr


def test_only_named_sdk_tools_are_accepted(tmp_path):
    result, receipt, _, _ = check_binding(tmp_path, tool="other")
    assert result.returncode != 0
    assert "unsupported project SDK command" in result.stderr
    assert receipt is None
