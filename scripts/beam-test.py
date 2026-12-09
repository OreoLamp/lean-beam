#!/usr/bin/env -S python3 -I
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Launch `uv run beam-test` for this checkout from a cleaned environment.

Stdlib only, so any `python3` can start it before uv resolves a project: ambient `UV_*` and
`VIRTUAL_ENV` selections, shell startup hooks and Python startup overrides would otherwise steer uv
or the suite. The startup policy itself is `tests/beam_test/test_env.py`'s.
"""

import importlib.util
import os
import shutil
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
# uv selectors that would pick another project, environment, config, or env file.
UV_SELECTORS = (
    "UV_PROJECT_ENVIRONMENT",
    "UV_PROJECT",
    "UV_WORKING_DIR",
    "UV_CONFIG_FILE",
    "UV_ENV_FILE",
    "UV_NO_PROJECT",
    "UV_ISOLATED",
    "VIRTUAL_ENV",
)


def _startup_policy():
    spec = importlib.util.spec_from_file_location("beam_test_env", REPO / "tests/beam_test/test_env.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main(argv):
    env = _startup_policy().startup_environment()
    for key in UV_SELECTORS:
        env.pop(key, None)
    uv = shutil.which("uv", path=env.get("PATH"))
    if uv is None:
        print("beam-test: install uv and put it on PATH (https://docs.astral.sh/uv/)", file=sys.stderr)
        return 127
    command = [uv, "--no-config", "run", "--locked", "--no-env-file", "--project", str(REPO), "beam-test", *argv]
    os.chdir(REPO)
    if os.name == "posix":
        os.umask(0o022)
        os.execve(uv, command, env)
    # Windows has no exec: wait and pass the status through.
    return subprocess.run(command, env=env, check=False).returncode


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
