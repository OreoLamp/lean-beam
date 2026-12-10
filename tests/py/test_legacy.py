# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The Bash adapter the `FROZEN` suites configure their environment through; deleted with them."""

import json
import sys
from pathlib import Path

import pytest
from beam_test import REPO_ROOT
from beam_test.env import case_environment
from beam_test.scratch import write_stub_command

READ_ENV = "import json, os; print(json.dumps(dict(os.environ)))"

pytestmark = pytest.mark.on("posix")


def test_shell_adapter_applies_policy_before_next_shell_starts(tmp_path, spawn):
    startup = tmp_path / "startup.bash"
    startup.write_text('export BEAM_BIN_HOME="/ran-startup"\nexport STARTUP_RAN=yes\n', encoding="utf-8")
    fixture = tmp_path / "owned '$HOME' α\npath\\c\\n"
    script = """
        source tests/lib/test-env.sh
        export BASH_ENV="$1" ENV="$1" PYTHONOPTIMIZE=1 PYTHONHOME=/invalid PYTHONPATH=/invalid
        export BEAM_BIN_HOME=/outside SHELLOPTS BASHOPTS
        beam_test_configure_env execution "$2"
        bash -c 'exec "$@"' child "$3" -c "$4"
    """
    result = spawn.run(
        ["bash", "-ec", script, "outer", startup, fixture, sys.executable, READ_ENV],
        cwd=REPO_ROOT,
        env=case_environment(tmp_path / "env"),
        timeout=10,
    )
    assert result.returncode == 0, result.stderr
    actual = json.loads(result.stdout)
    assert Path(actual["HOME"]) == fixture / "home"
    assert actual.keys().isdisjoint(
        {
            "BASH_ENV",
            "ENV",
            "SHELLOPTS",
            "BASHOPTS",
            "PYTHONOPTIMIZE",
            "PYTHONHOME",
            "PYTHONPATH",
            "BEAM_BIN_HOME",
            "STARTUP_RAN",
        }
    )


def test_shell_adapter_requires_successful_policy_exit(tmp_path, spawn):
    (tmp_path / "bin").mkdir()
    write_stub_command(tmp_path / "bin", "python3", "import sys\nprint('done')\nsys.exit(23)\n")
    env = case_environment(tmp_path / "env")
    env["PATH"] = f"{tmp_path / 'bin'}:{env['PATH']}"
    result = spawn.run(
        ["bash", "-ec", ". tests/lib/test-env.sh; beam_test_configure_env startup; echo continued"],
        cwd=REPO_ROOT,
        env=env,
        timeout=10,
    )
    assert result.returncode == 23 and result.stdout == ""
