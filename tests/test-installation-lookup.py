#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""The lookup remedy is a POSIX command line that runs the source installer exactly."""

import json
import shutil
import subprocess
import tempfile
from pathlib import Path

from beam_test.test_env import prepare_execution_environment, prepare_legacy_python

if __name__ == "__main__":
    prepare_legacy_python()

ROOT = Path(__file__).resolve().parent.parent
FIXTURE = ROOT / ".lake/build/bin/beam-installation-construction-fixture"


def main():
    with tempfile.TemporaryDirectory(prefix="beam installation lookup-") as temporary:
        directory = Path(temporary).resolve()
        environment = prepare_execution_environment(directory)
        recipe = subprocess.run(
            [FIXTURE, "lookup-remedy", directory],
            env=environment,
            check=True,
            capture_output=True,
            text=True,
            timeout=30,
        )
        remedy = json.loads(recipe.stdout)
        # Execute only a stand-in source installer that records its root and arguments.
        checkout = directory / "Beam checkout's"
        (checkout / "scripts").mkdir(parents=True)
        installer = checkout / "scripts/install-beam.sh"
        installer.write_text('#!/bin/sh\nprintf \'%s\\0\' "$BEAM_INSTALL_ROOT" "$@" > remedy-arguments\n')
        installer.chmod(0o755)
        bash = shutil.which("bash")
        assert bash, "remedy qualification requires POSIX Bash"
        executed = subprocess.run(
            [bash, "-c", remedy["command"]], cwd=checkout, env=environment, capture_output=True, text=True, timeout=15
        )
        assert executed.returncode == 0, (executed.args, executed.stdout, executed.stderr)
        arguments = (checkout / "remedy-arguments").read_bytes().split(b"\0")
        assert arguments.pop() == b"", arguments
        assert [argument.decode("utf-8") for argument in arguments] == [
            remedy["installRoot"],
            "--toolchain",
            "leanprover/lean4:v4.35.0",
            "--custom-toolchain",
            "retained'alias",
            "--custom-toolchain",
            "requested'alias",
        ]


if __name__ == "__main__":
    main()
