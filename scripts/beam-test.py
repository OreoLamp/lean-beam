#!/usr/bin/env -S python3 -I
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Launch `uv run beam-test` for this checkout from a cleaned environment.

Stdlib only, so any `python3` can start it before uv resolves a project. The startup policy in
`tests/beam_test/env.py` drops ambient uv selections, shell startup hooks and Python startup
overrides that would otherwise steer uv or the suite.
"""

import importlib.util
import os
import shutil
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent


def _startup_policy():
    spec = importlib.util.spec_from_file_location("beam_test_env", REPO / "tests/beam_test/env.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _uv(path):
    """`uv` from `path`'s directories alone, made absolute: Windows `which` would try the current
    directory first, and a relative result would no longer name it after the `chdir` below."""
    for directory in filter(None, (path or "").split(os.pathsep)):
        if found := shutil.which(os.path.join(directory, "uv")):
            return os.path.abspath(found)
    return None


def main(argv):
    env = _startup_policy().startup_environment()
    uv = _uv(env.get("PATH"))
    if uv is None:
        print("beam-test: install uv and put it on PATH (https://docs.astral.sh/uv/)", file=sys.stderr)
        return 127
    command = [uv, "--no-config", "run", "--locked", "--no-env-file", "--project", str(REPO), "beam-test", *argv]
    os.chdir(REPO)
    if os.name == "posix":
        os.umask(0o022)
        os.execve(uv, command, env)
    # Windows has no exec: wait and pass the status through. The console delivers Ctrl-C to the
    # child too, so keep waiting for its own cleanup rather than killing it as `subprocess.run` would.
    process = subprocess.Popen(command, env=env)
    while True:
        try:
            return process.wait()
        except KeyboardInterrupt:
            continue


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
