# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Timing must preserve failures, caller cleanup, and compact successful logs."""

import os
import re
import shlex
import subprocess
from pathlib import Path

import pytest
from beam_test.test_env import startup_environment

pytestmark = pytest.mark.unit

REPO = Path(__file__).resolve().parents[2]
STEPS = REPO / "tests/lib/ci-steps.sh"
HELPERS = ["run_step", "run_quiet_step"]


def child(status):
    """An external command with both output streams and the given exit status."""
    return shlex.join(["sh", "-c", f"echo 'child stdout'; echo 'child stderr' >&2; exit {status}"])


@pytest.fixture
def steps(tmp_path):
    captures = tmp_path / "captures"
    captures.mkdir()
    env = dict(startup_environment(), TMPDIR=str(captures), BEAM_TEST_SUITE="timing-test")
    env.pop("GITHUB_ACTIONS", None)

    def run(source, **overrides):
        return subprocess.run(
            ["bash", "-eu", "-c", f". {shlex.quote(str(STEPS))}\n{source}"],
            check=False,
            cwd=REPO,
            env={**env, **overrides},
            text=True,
            capture_output=True,
            timeout=10,
        )

    run.captures = captures
    return run


def test_quiet_success_keeps_timing_and_removes_capture(steps):
    result = steps(f"run_quiet_step 'leaf with spaces' {child(0)}")
    assert result.returncode == 0, result
    assert "[timing-test] leaf with spaces\n" in result.stdout
    assert re.search(r"leaf with spaces finished in \d+s", result.stdout)
    assert "child stdout" not in result.stdout
    assert result.stderr == ""
    assert list(steps.captures.iterdir()) == []


def test_failure_preserves_status_output_and_caller_exit_trap(steps):
    result = steps(
        f"""
trap 'printf "caller cleanup\\n"' EXIT
run_quiet_step 'failing leaf' {child(73)}
printf 'must not run\\n'
""",
        GITHUB_ACTIONS="true",
    )
    assert result.returncode == 73, result
    assert "child stdout" in result.stderr
    assert "child stderr" in result.stderr
    assert "exit status 73" in result.stderr
    assert "::group::failing leaf\n" in result.stdout
    assert "::endgroup::\n" in result.stdout
    assert "caller cleanup\n" in result.stdout
    assert "must not run" not in result.stdout
    assert list(steps.captures.iterdir()) == []


@pytest.mark.parametrize("helper", HELPERS)
def test_conditional_caller_keeps_status_and_errexit(steps, helper):
    result = steps(f"""
if {helper} leaf {child(73)}; then exit 99; else rc=$?; fi
printf 'observed status %s\\n' "$rc"
false
printf 'must not run\\n'
""")
    assert result.returncode == 1, result
    assert "observed status 73\n" in result.stdout
    assert "must not run" not in result.stdout


@pytest.mark.parametrize(("command_status", "expected"), [(73, 73), (0, 19)])
def test_capture_cleanup_failure_does_not_replace_command_failure(steps, tmp_path, command_status, expected):
    binary = tmp_path / "bin"
    binary.mkdir()
    (binary / "rm").write_text("#!/bin/sh\nexit 19\n", encoding="utf-8")
    (binary / "rm").chmod(0o755)
    path = str(binary) + os.pathsep + startup_environment()["PATH"]
    result = steps(f"run_quiet_step leaf {child(command_status)}", PATH=path)
    assert result.returncode == expected, result


def test_quiet_step_keeps_named_host_skip(steps):
    result = steps("run_quiet_step leaf printf 'host skip fixture: unavailable\\nordinary output\\n'")
    assert result.returncode == 0, result
    assert result.stderr == "host skip fixture: unavailable\n"


def test_seed_step_stops_when_a_toolchain_link_fails(steps):
    result = steps("""
. tests/lib/install-fixtures.sh
mkdir -p "$TMPDIR/source/toolchains/"{first,second}
ln() {
  if [ "${2##*/}" = first ]; then return 19; fi
  printf 'must not link later toolchain\\n'
}
run_step seed beam_test_seed_elan_home "$TMPDIR/destination" "$TMPDIR/source" require first second
""")
    assert result.returncode == 19, result
    assert "must not link later toolchain" not in result.stdout


def test_capture_creation_failure_does_not_run_command(steps):
    result = steps(
        f"""
mktemp() {{ printf 'fixture capture creation failed\\n' >&2; return 23; }}
trap 'printf "caller cleanup\\n"' EXIT
run_quiet_step leaf {child(0)}
printf 'must not run\\n'
""",
        GITHUB_ACTIONS="true",
    )
    assert result.returncode == 23, result
    assert "fixture capture creation failed" in result.stderr
    assert "child stdout" not in result.stdout + result.stderr
    assert "child stderr" not in result.stdout + result.stderr
    assert "::endgroup::\n" in result.stdout
    assert "caller cleanup\n" in result.stdout
    assert "must not run" not in result.stdout
    assert list(steps.captures.iterdir()) == []


@pytest.mark.parametrize("status", [0, 73])
@pytest.mark.parametrize("helper", HELPERS)
def test_disabled_errexit_stays_disabled(steps, helper, status):
    result = steps(f"""
set +e
{helper} leaf {child(status)}
rc=$?
printf 'observed status %s\\n' "$rc"
case "$-" in *e*) exit 99 ;; esac
false
printf 'caller continues\\n'
""")
    assert result.returncode == 0, result
    assert f"observed status {status}\n" in result.stdout
    assert "caller continues\n" in result.stdout
    assert list(steps.captures.iterdir()) == []
