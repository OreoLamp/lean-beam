# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""Stage already-built same-compiler files through the real construction finalizer."""

import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from beam_test.preflight import admit_pinned_sdk
from beam_test.test_env import prepare_construction_environment, prepare_legacy_python

REPO = Path(__file__).resolve().parent.parent
EXE = ".exe" if os.name == "nt" else ""


def stage(root, *, constructor_overrides=None, extra_target=None):
    selector = (REPO / "lean-toolchain").read_text(encoding="utf-8").strip()
    sdk = admit_pinned_sdk(selector)
    compiler = sdk / "bin" / ("lean" + EXE)

    # Keep every construction-side mutable default under a root owned by this stage call.
    with tempfile.TemporaryDirectory(prefix="beam-stage-env-") as temporary:
        scratch = Path(temporary).resolve()
        build_env = prepare_construction_environment(scratch)
        reported_prefix = subprocess.run(
            [compiler, "--print-prefix"],
            cwd=REPO,
            check=True,
            capture_output=True,
            text=True,
            env=build_env,
            timeout=15,
        ).stdout.strip()
        reported_path = Path(reported_prefix) if reported_prefix else None
        actual_prefix = reported_path.resolve() if reported_path is not None and reported_path.is_absolute() else None
        if actual_prefix != sdk:
            raise SystemExit(
                f"Admitted SDK prefix mismatch for {selector}: lean reports {reported_prefix!r}, "
                f"but the admitted SDK is {sdk}. Repair the host Elan selector and retry."
            )
        commit = subprocess.run(
            ["git", "rev-parse", "HEAD"],
            cwd=REPO,
            check=True,
            capture_output=True,
            text=True,
            env=build_env,
            timeout=15,
        ).stdout.strip()
        constructor_env = (
            prepare_construction_environment(scratch, overrides=constructor_overrides)
            if constructor_overrides
            else build_env
        )
        result = subprocess.run(
            [
                REPO / ".lake/build/bin" / ("beam-installation-stage-fixture" + EXE),
                REPO,
                root,
                compiler,
                selector,
                commit,
                *([extra_target] if extra_target is not None else []),
            ],
            cwd=REPO,
            capture_output=True,
            text=True,
            timeout=90,
            env=constructor_env,
        )
        assert result.returncode == 0, (result.stdout, result.stderr)
    return sdk


def prepare_project(root, compiler_prefix):
    """Build isolated project inputs with the fixture's explicitly selected compiler."""
    shutil.copytree(REPO / "tests/save_olean_project", root, ignore=shutil.ignore_patterns(".beam", ".lake"))
    (root / "lean-toolchain").write_text(str(compiler_prefix) + "\n")
    result = subprocess.run(
        [compiler_prefix / "bin" / ("lake" + EXE), "--no-cache", "build"],
        cwd=root,
        text=True,
        capture_output=True,
        timeout=120,
        env=prepare_construction_environment(root / ".beam-test-env"),
    )
    assert result.returncode == 0, (result.stdout, result.stderr)


if __name__ == "__main__":
    prepare_legacy_python()
    import argparse

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--project", type=Path)
    arguments = parser.parse_args()
    compiler = stage(arguments.root.resolve())
    if arguments.project is not None:
        prepare_project(arguments.project.resolve(), compiler)
