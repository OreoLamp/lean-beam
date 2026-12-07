# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Every orchestrated step settles its process group, keeps evidence, and is bounded."""

import os
import signal
import subprocess
import sys
import time
from pathlib import Path

import pytest
from beam_test import cli
from beam_test import runner as runner_module
from beam_test.process_watchdog import LeakedProcesses, run_with_watchdog
from beam_test.runner import BUILD_TIMEOUT, STEP_TIMEOUT, Runner, Step, SuiteContext

pytestmark = pytest.mark.unit
REPO = Path(__file__).resolve().parents[2]
linux_only = pytest.mark.skipif(sys.platform != "linux", reason="reaping adopted descendants needs a subreaper")

# The leader records its sleeper's PID, then exits without waiting for it.
LEADER = """
import pathlib, subprocess, sys
sleeper = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'],
                           start_new_session=sys.argv[2] == 'detached')
pathlib.Path(sys.argv[1]).write_text(str(sleeper.pid))
print('leader finished', flush=True)
sys.exit(int(sys.argv[3]))
"""


def _reap(pid_file):
    """Reap the adopted sleeper and return its wait status."""
    pid = int(pid_file.read_text())
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        waited, status = os.waitpid(pid, os.WNOHANG)
        if waited:
            return status
        time.sleep(0.01)
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)
    pytest.fail(f"sleeper {pid} was still running")


def _leader(pid_file, group, status):
    return [sys.executable, "-c", LEADER, str(pid_file), group, str(status)]


@linux_only
def test_successful_leader_with_a_same_group_survivor_is_a_reported_leak(tmp_path):
    pid_file = tmp_path / "sleeper.pid"
    with pytest.raises(LeakedProcesses) as raised:
        run_with_watchdog(_leader(pid_file, "same", 0), timeout=10, scratch=tmp_path)
    assert raised.value.result.returncode == 0
    assert "leader finished" in raised.value.result.stdout
    assert raised.value.survivors[0].startswith(pid_file.read_text() + " ")
    status = _reap(pid_file)
    assert os.WIFSIGNALED(status) and os.WTERMSIG(status) == signal.SIGKILL, status


@linux_only
def test_failed_leader_keeps_its_status_and_names_the_killed_survivor(tmp_path):
    pid_file = tmp_path / "sleeper.pid"
    result = run_with_watchdog(_leader(pid_file, "same", 9), timeout=10, scratch=tmp_path)
    assert result.returncode == 9
    assert f"watchdog killed surviving same-group process(es): {pid_file.read_text()} " in result.stderr
    status = _reap(pid_file)
    assert os.WIFSIGNALED(status) and os.WTERMSIG(status) == signal.SIGKILL, status


@linux_only
def test_a_descendant_in_its_own_session_is_not_a_group_leak(tmp_path):
    # Beam daemons start with setsid; the watchdog owns only the leader's process group.
    pid_file = tmp_path / "sleeper.pid"
    try:
        result = run_with_watchdog(_leader(pid_file, "detached", 0), timeout=10, scratch=tmp_path)
        assert result.returncode == 0 and "watchdog" not in result.stderr
    finally:
        os.kill(int(pid_file.read_text()), signal.SIGKILL)
    status = _reap(pid_file)
    assert os.WIFSIGNALED(status) and os.WTERMSIG(status) == signal.SIGKILL, status


def test_interrupted_command_carries_its_captured_output(tmp_path, monkeypatch):
    marker = tmp_path / "printed"
    original = subprocess.Popen.wait
    interrupted = []

    def wait(self, timeout=None):
        if interrupted:
            return original(self, timeout=timeout)
        interrupted.append(self.pid)
        deadline = time.monotonic() + 10
        while not marker.exists():
            assert time.monotonic() < deadline, "child never printed"
            time.sleep(0.01)
        raise KeyboardInterrupt

    monkeypatch.setattr(subprocess.Popen, "wait", wait)
    code = (
        "import pathlib, sys, time; print('evidence ' + 'before interrupt', flush=True); "
        "pathlib.Path(sys.argv[1]).touch(); time.sleep(30)"
    )
    with pytest.raises(KeyboardInterrupt) as raised:
        run_with_watchdog([sys.executable, "-c", code, str(marker)], timeout=30, scratch=tmp_path)
    assert "evidence before interrupt" in raised.value.output


def test_suite_context_prints_the_interrupted_commands_tail(tmp_path, monkeypatch, capsys):
    def interrupted(command, **kwargs):
        error = KeyboardInterrupt()
        error.output, error.stderr = "partial stdout\n", "partial stderr\n"
        raise error

    monkeypatch.setattr(runner_module, "run_with_watchdog", interrupted)
    with SuiteContext("interrupt", REPO, tmp_path, {}, Runner(), {}) as ctx, pytest.raises(KeyboardInterrupt):
        ctx.run("true")
    captured = capsys.readouterr()
    assert "partial stdout" in captured.out and "partial stderr" in captured.err


def test_interrupt_stops_the_suite_with_a_summary_and_status_130(tmp_path, monkeypatch, capsys):
    invoked = []

    def run(self, *command, **kwargs):
        invoked.append(command)
        raise KeyboardInterrupt

    monkeypatch.setattr(SuiteContext, "run", run)
    assert cli.run_suite(["lint"], None, REPO, tmp_path, {}) == 130
    assert invoked == [("bash", "scripts/lint-shell.sh")]
    captured = capsys.readouterr()
    assert "[beam-test] interrupted shell-lint after " in captured.out
    assert "0 passed, 0 failed, 0 blocked, 0 skipped, 1 interrupted" in captured.out
    assert "later steps did not run" in captured.err
    assert not list(tmp_path.glob("beam-checks-*"))


@linux_only
def test_step_with_a_leaked_process_fails_and_later_steps_run(tmp_path, capsys):
    pid_file = tmp_path / "sleeper.pid"
    runner = Runner()
    with SuiteContext("leak", REPO, tmp_path, {}, runner, {}) as ctx:
        runner.execute(
            [Step("leaky", lambda: ctx.run(*_leader(pid_file, "same", 0))), Step("independent", lambda: None)]
        )
    assert runner.summary() == 1
    assert runner.outcomes["leaky"].status == "failed"
    assert "outlived the successful leader" in runner.outcomes["leaky"].detail
    assert runner.outcomes["independent"].status == "passed"
    assert "leader finished" in capsys.readouterr().out
    status = _reap(pid_file)
    assert os.WIFSIGNALED(status) and os.WTERMSIG(status) == signal.SIGKILL, status


def test_every_command_gets_a_deadline(tmp_path, monkeypatch):
    seen = []

    def record(command, *, timeout, **kwargs):
        seen.append(timeout)
        return subprocess.CompletedProcess(command, 0, "", "")

    monkeypatch.setattr(runner_module, "run_with_watchdog", record)
    with SuiteContext("bounded", REPO, tmp_path, {}, Runner(), {"repo": ("selector", tmp_path)}) as ctx:
        ctx.run("true")
        ctx.run("true", timeout=7)
        ctx.build("target")
    assert seen == [STEP_TIMEOUT, 7, BUILD_TIMEOUT]


@pytest.mark.parametrize(
    ("selection", "deadline"), [("pure", 30), ("runtime", 120), ("loopback", 120), ("worker", 300)]
)
def test_lean_selection_uses_its_own_watchdog(tmp_path, monkeypatch, selection, deadline):
    seen = []

    def record(command, *, timeout, **kwargs):
        seen.append((command[1:], timeout))
        return subprocess.CompletedProcess(command, 0, "", "")

    monkeypatch.setattr(runner_module, "run_with_watchdog", record)
    with SuiteContext("bounded", REPO, tmp_path, {}, Runner(), {"repo": ("selector", tmp_path)}) as ctx:
        ctx.lean_cases(selection)
    assert seen == [(("--suite", selection), deadline)]


def test_timed_out_command_is_a_labelled_failure(tmp_path):
    runner = Runner()
    with SuiteContext("timeout", REPO, tmp_path, {}, runner, {}) as ctx:
        runner.execute(
            [Step("hung", lambda: ctx.run(sys.executable, "-c", "import time; time.sleep(30)", timeout=0.1))]
        )
    assert runner.outcomes["hung"].status == "failed"
    assert "exceeded 0.1s" in runner.outcomes["hung"].detail


def test_lsp_inventory_matches_the_fixture_folders(tmp_path):
    from beam_test import lsp_suite

    class Context:
        repo = REPO

    lsp_suite._inventory_check(Context)
    for folder, suffix in (("tests/interactive", ".lean"), ("tests/scenario", ".scn")):
        (tmp_path / folder).mkdir(parents=True)
    for name in lsp_suite.INTERACTIVE_CASES:
        (tmp_path / "tests/interactive" / f"{name}.lean").touch()
    for name in lsp_suite.SCENARIO_CASES[1:]:
        (tmp_path / "tests/scenario" / f"{name}.scn").touch()
    (tmp_path / "tests/scenario/unregistered.scn").touch()
    Context.repo = tmp_path
    with pytest.raises(AssertionError) as raised:
        lsp_suite._inventory_check(Context)
    message = str(raised.value)
    assert "unregistered ['unregistered']" in message
    assert f"missing [{lsp_suite.SCENARIO_CASES[0]!r}]" in message
