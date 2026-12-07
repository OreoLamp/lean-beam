# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Author: Emilio J. Gallego Arias

"""Toolchain CI matrix generation and policy rejection, without parsing workflow YAML."""

import importlib.util
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest
from beam_test.test_env import startup_environment

pytestmark = pytest.mark.unit

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts/ci-toolchains.py"
_spec = importlib.util.spec_from_file_location("ci_toolchains", SCRIPT)
ci = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ci)

# Synthetic policy stays independent of the project's moving support window.
PINNED = "leanprover/lean4:v99.2.0-rc1"
STABLE = "leanprover/lean4:v99.1.2"
LINES = "leanprover/lean4:v99.2\nleanprover/lean4:v99.1\n"
VALIDATED = f"{PINNED}\n{STABLE}\n"


def write_policy(root, *, validated=VALIDATED, lines=LINES, pinned=PINNED):
    root.mkdir(parents=True, exist_ok=True)
    for name, text in [
        ("validated-lean-toolchains", validated),
        ("compatible-lean-release-lines", lines),
        ("lean-toolchain", pinned + "\n"),
    ]:
        if text is not None:
            (root / name).write_text(text, encoding="utf-8")
    return root


@pytest.mark.parametrize(
    ("policy", "expected"),
    [
        pytest.param({}, [PINNED, STABLE], id="fixture-policy"),
        pytest.param(
            {"validated": f"{PINNED}\nleanprover/lean4:v99.1.3\n"},
            [PINNED, "leanprover/lean4:v99.1.3"],
            id="registry-update-changes-matrix",
        ),
        pytest.param(
            {"validated": f" # supported points\n\n  {STABLE}  \n\t{PINNED}\r\n"},
            [STABLE, PINNED],
            id="comments-whitespace-and-registry-order",
        ),
        pytest.param(
            {"validated": f"leanprover/lean4:v99.2.0-rc7\n{STABLE}\n", "pinned": "leanprover/lean4:v99.2.0-rc7"},
            ["leanprover/lean4:v99.2.0-rc7", STABLE],
            id="pinned-release-candidate",
        ),
    ],
)
def test_valid_policy_publishes_registry_order(tmp_path, policy, expected):
    assert ci.validated_toolchains(write_policy(tmp_path, **policy)) == expected


@pytest.mark.parametrize(
    ("policy", "message"),
    [
        pytest.param(
            {"validated": f"{PINNED}\n{STABLE}-rc1\n"},
            "only the pinned default may be a release candidate",
            id="unpinned-release-candidate",
        ),
        pytest.param(
            {"validated": f"leanprover/lean4:v99.2.0-rc01\n{STABLE}\n", "pinned": "leanprover/lean4:v99.2.0-rc01"},
            "expected a canonical Lean toolchain",
            id="noncanonical-pinned-release-candidate",
        ),
        *(
            pytest.param({"validated": f"{PINNED}\n{candidate}\n"}, "expected a canonical Lean toolchain", id=name)
            for name, candidate in [
                ("leading-zero", "leanprover/lean4:v99.01.2"),
                ("nightly", "leanprover/lean4:nightly-2026-10-13"),
                ("trailing-quote", STABLE + '"'),
                ("trailing-text", STABLE + " extra"),
            ]
        ),
        pytest.param(
            {"validated": f"{PINNED}\n{STABLE}\nleanprover/lean4:v99.1.3\n"},
            "expected exactly one validated point for leanprover/lean4:v99.1, found 2",
            id="two-points-in-one-line",
        ),
        pytest.param(
            {"validated": f"{PINNED}\nleanprover/lean4:v99.2.0\n{STABLE}\n"},
            "expected exactly one validated point for leanprover/lean4:v99.2, found 2",
            id="stable-and-candidate-in-one-line",
        ),
        pytest.param(
            {"validated": f"{PINNED}\n"},
            "expected exactly one validated point for leanprover/lean4:v99.1, found 0",
            id="uncovered-release-line",
        ),
        pytest.param(
            {"validated": f"{PINNED}\n{STABLE}\nleanprover/lean4:v999.0.0\n"},
            "validated toolchain is outside compatible-lean-release-lines",
            id="outside-supported-lines",
        ),
        pytest.param(
            {"pinned": "leanprover/lean4:v999.0.0"}, "pinned toolchain is not validated", id="unvalidated-default"
        ),
        pytest.param(
            {"validated": VALIDATED + PINNED + "\n"},
            "validated-lean-toolchains:3: duplicate validated Lean toolchain",
            id="duplicate-toolchain",
        ),
        pytest.param(
            {"lines": LINES + "leanprover/lean4:v99.2\n"},
            "compatible-lean-release-lines:3: duplicate compatible Lean release line",
            id="duplicate-release-line",
        ),
        pytest.param(
            {"lines": "leanprover/lean4:v99.2\nleanprover/lean4:v99.1.1\n"},
            "invalid compatible Lean release line",
            id="malformed-release-line",
        ),
        pytest.param(
            {"validated": "# empty\n\n"}, "no validated Lean toolchains listed", id="empty-validated-registry"
        ),
        pytest.param(
            {"lines": "# empty\n\n"}, "no compatible Lean release lines listed", id="empty-release-line-registry"
        ),
    ],
)
def test_policy_violation_is_rejected(tmp_path, policy, message):
    with pytest.raises(ValueError, match=re.escape(message)):
        ci.validated_toolchains(write_policy(tmp_path, **policy))


def test_missing_registry_is_a_read_failure(tmp_path):
    with pytest.raises(FileNotFoundError, match="validated-lean-toolchains"):
        ci.validated_toolchains(write_policy(tmp_path, validated=None))


def test_checked_in_policy_is_valid_and_includes_the_pinned_toolchain():
    pinned = (REPO / "lean-toolchain").read_text(encoding="utf-8").strip()
    assert pinned in ci.validated_toolchains(REPO)


def _run_copied_script(root, cwd):
    (root / "scripts").mkdir()
    shutil.copyfile(SCRIPT, root / "scripts/ci-toolchains.py")
    return subprocess.run(
        [sys.executable, str(root / "scripts/ci-toolchains.py")],
        cwd=cwd,
        env=startup_environment(),
        capture_output=True,
        text=True,
        check=False,
        timeout=10,
    )


def test_cli_reads_policy_beside_the_script_and_prints_one_compact_line(tmp_path):
    root = write_policy(tmp_path / "checkout")
    # A conflicting policy in the caller's directory must not be read.
    caller = write_policy(tmp_path / "caller", validated=f"{PINNED}\n")
    result = _run_copied_script(root, caller)
    matrix = json.dumps([PINNED, STABLE], separators=(",", ":"))
    assert (result.returncode, result.stdout, result.stderr) == (0, matrix + "\n", "")


def test_cli_failure_reports_without_a_partial_matrix_or_traceback(tmp_path):
    root = write_policy(tmp_path, validated=None)
    result = _run_copied_script(root, tmp_path)
    assert result.returncode == 1
    assert result.stdout == ""
    assert result.stderr.startswith("toolchain CI matrix: ")
    assert "validated-lean-toolchains" in result.stderr
    assert "Traceback" not in result.stderr
