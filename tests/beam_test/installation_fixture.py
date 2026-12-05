# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""Own construction and staging of already-built same-compiler installation fixtures."""

import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from .preflight import admit_pinned_sdk
from .test_env import apply_overrides, prepare_construction_environment, prepare_legacy_python

REPO = Path(__file__).resolve().parents[2]
EXE = ".exe" if os.name == "nt" else ""


def stage(root, *, repo=REPO, admitted=None, build_env=None, constructor_overrides=None, extra_target=None):
    """Stage built artifacts, optionally consuming admission and env owned by an orchestrator."""
    repo = Path(repo).resolve()
    if admitted is None:
        selector = (repo / "lean-toolchain").read_text(encoding="utf-8").strip()
        sdk = admit_pinned_sdk(selector)
    else:
        selector, sdk = admitted
        selector = str(selector)
        sdk = Path(sdk).resolve()
    compiler = sdk / "bin" / ("lean" + EXE)

    # Standalone callers get an owned environment; the orchestrator supplies its existing one.
    owned_environment = tempfile.TemporaryDirectory(prefix="beam-stage-env-") if build_env is None else None
    try:
        if owned_environment is not None:
            scratch = Path(owned_environment.name).resolve()
            stage_env = prepare_construction_environment(scratch)
        else:
            stage_env = build_env
        constructor_env = (
            apply_overrides(dict(stage_env), constructor_overrides) if constructor_overrides else stage_env
        )
        reported_prefix = subprocess.run(
            [compiler, "--print-prefix"],
            cwd=repo,
            check=True,
            capture_output=True,
            text=True,
            env=stage_env,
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
            cwd=repo,
            check=True,
            capture_output=True,
            text=True,
            env=stage_env,
            timeout=15,
        ).stdout.strip()
        result = subprocess.run(
            [
                repo / ".lake/build/bin" / ("beam-installation-stage-fixture" + EXE),
                repo,
                root,
                compiler,
                selector,
                commit,
                *([extra_target] if extra_target is not None else []),
            ],
            cwd=repo,
            capture_output=True,
            text=True,
            timeout=90,
            check=False,
            env=constructor_env,
        )
        assert result.returncode == 0, (result.stdout, result.stderr)
    finally:
        if owned_environment is not None:
            owned_environment.cleanup()
    return sdk


def prepare_project(root, compiler_prefix, *, repo=REPO, build_env=None):
    """Build isolated project inputs with the fixture's explicitly selected compiler."""
    repo = Path(repo).resolve()
    shutil.copytree(repo / "tests/save_olean_project", root, ignore=shutil.ignore_patterns(".beam", ".lake"))
    (root / "lean-toolchain").write_text(str(compiler_prefix) + "\n")
    if build_env is None:
        build_env = prepare_construction_environment(root / ".beam-test-env")
    result = subprocess.run(
        [compiler_prefix / "bin" / ("lake" + EXE), "--no-cache", "build"],
        cwd=root,
        text=True,
        capture_output=True,
        timeout=120,
        check=False,
        env=build_env,
    )
    assert result.returncode == 0, (result.stdout, result.stderr)


def main():
    prepare_legacy_python()
    import argparse

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--project", type=Path)
    arguments = parser.parse_args()
    compiler = stage(arguments.root.resolve())
    if arguments.project is not None:
        prepare_project(arguments.project.resolve(), compiler)


if __name__ == "__main__":
    main()
