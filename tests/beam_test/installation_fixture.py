# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""Own construction and staging of already-built same-compiler installation fixtures."""

import os
import subprocess
import sys
import tempfile
from pathlib import Path

from .preflight import admit_pinned_sdk
from .test_env import apply_overrides, prepare_construction_environment, prepare_legacy_python

REPO = Path(__file__).resolve().parents[2]
EXE = ".exe" if os.name == "nt" else ""
# The checkout's `Beam.LSP:shared` build product, as staged beside each target's daemon.
PLUGIN = {"darwin": "libbeam_Beam_LSP.dylib", "win32": "beam_Beam_LSP.dll"}.get(sys.platform, "libbeam_Beam_LSP.so")


def stage(
    root,
    *,
    repo=REPO,
    admitted=None,
    build_env=None,
    constructor_overrides=None,
    extra_target=None,
    extra_target_builds=(),
):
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
        extra_args = ["--extra-lean", str(extra_target)] if extra_target is not None else []
        for extra_selector, extra_lean, extra_workspace in extra_target_builds:
            extra_args.extend(["--target-build", str(extra_selector), str(extra_lean), str(extra_workspace)])
        result = subprocess.run(
            [
                repo / ".lake/build/bin" / ("beam-installation-stage-fixture" + EXE),
                repo,
                root,
                compiler,
                selector,
                commit,
                *extra_args,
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


def main():
    prepare_legacy_python()
    import argparse

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    stage(parser.parse_args().root.resolve())


if __name__ == "__main__":
    main()
