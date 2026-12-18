# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""`processes.run` output, status, deadlines, and process-group ownership contracts."""

import contextlib
import os
import signal
import stat
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from functools import partial
from unittest.mock import Mock, patch

import psutil
import pytest
from beam_test import REPO_ROOT, processes
from beam_test.env import case_environment
from beam_test.polling import wait_until

linux_only = pytest.mark.on("linux")


@pytest.fixture
def run_child(tmp_path, spawn):
    return partial(spawn.run, cwd=tmp_path, env=case_environment(tmp_path / "env"), scratch=tmp_path)


@pytest.fixture
def adopted_child(tmp_path, adopt_fixture_descendants):
    """Reap the case's recorded Linux descendant, even if a watchdog assertion fails."""
    pid_file = tmp_path / "child.pid"
    settled = False

    def reap(*, force=False):
        nonlocal settled
        pid = int(pid_file.read_text())
        if force:
            with contextlib.suppress(ProcessLookupError):
                os.kill(pid, signal.SIGKILL)

        def reaped():
            waited, status = os.waitpid(pid, os.WNOHANG)
            # A tuple, since an exit status of 0 is falsy.
            return (status,) if waited == pid else None

        (status,) = wait_until(reaped, f"the fixture to reap owned child {pid}", timeout=5, interval=0.01)
        settled = True
        return status

    yield pid_file, reap

    if pid_file.exists() and not settled:
        reap(force=True)


def test_success_keeps_stdout_and_diagnostic_stderr(run_child):
    result = run_child(
        [sys.executable, "-c", "import sys; print('ok'); print('diagnostic', file=sys.stderr)"], timeout=5
    )
    assert result.returncode == 0
    assert result.stdout == "ok\n"
    assert result.stderr == "diagnostic\n"


def test_nonzero_exit_is_preserved(run_child):
    result = run_child([sys.executable, "-c", "import sys; print('failure', file=sys.stderr); sys.exit(7)"], timeout=5)
    assert result.returncode == 7
    assert "failure" in result.stderr


def test_output_capture_is_bounded_and_keeps_tail(run_child):
    result = run_child([sys.executable, "-c", "print('x' * (2 * 1024 * 1024)); print('retained tail')"], timeout=5)
    assert len(result.stdout) < 1024 * 1024 + 100
    assert result.stdout.endswith("retained tail\n")


def test_observer_sees_full_output_before_bounded_tail(run_child):
    observed = []
    result = run_child(
        [sys.executable, "-c", "print('x' * (2 * 1024 * 1024)); print('retained tail')"],
        timeout=5,
        observe=lambda stdout, stderr: observed.append(stdout.read()),
    )
    assert len(observed[0]) > 2 * 1024 * 1024
    assert observed[0].endswith("retained tail\n")
    assert len(result.stdout) < 1024 * 1024 + 100
    assert result.stdout.endswith("retained tail\n")


def test_observer_buffer_keeps_exact_bytes_that_tails_normalize(run_child):
    observed = []
    result = run_child(
        [sys.executable, "-c", r"import sys; sys.stdout.buffer.write(b'\xff\r\n')"],
        timeout=5,
        observe=lambda stdout, stderr: observed.append(stdout.buffer.read()),
    )
    assert observed == [b"\xff\r\n"]
    assert result.stdout == "�\n"


def test_none_timeout_uses_file_backed_capture_and_explicit_scratch(tmp_path, run_child):
    popen = subprocess.Popen
    waits = []

    def check_regular_capture(*args, **kwargs):
        proc = popen(*args, **kwargs)
        if args[0][0] == sys.executable:
            assert stat.S_ISREG(os.fstat(kwargs["stdout"].fileno()).st_mode)
            assert stat.S_ISREG(os.fstat(kwargs["stderr"].fileno()).st_mode)
            proc.wait = Mock(wraps=proc.wait)
            waits.append(proc.wait)
        return proc

    with (
        patch.object(processes.subprocess, "Popen", side_effect=check_regular_capture),
        patch.object(processes.tempfile, "TemporaryFile", wraps=processes.tempfile.TemporaryFile) as capture,
    ):
        run_child([sys.executable, "-c", "pass"], timeout=None)
    assert [call.kwargs["dir"] for call in capture.call_args_list] == [tmp_path] * 3
    (wait,) = waits
    wait.assert_called_once_with(timeout=None)


@linux_only
def test_observer_excludes_output_written_after_leader_exit(tmp_path, run_child, adopted_child):
    pid_file, reap = adopted_child
    ready = tmp_path / "ready"
    release = tmp_path / "release"
    writer = """
import os, pathlib, sys, time
pid_file, ready, release = map(pathlib.Path, sys.argv[1:])
writing = pid_file.with_suffix('.tmp')
writing.write_text(str(os.getpid()))
writing.replace(pid_file)
print('writer ready', flush=True)
ready.touch()
deadline = time.monotonic() + 10
while not release.exists() and time.monotonic() < deadline:
    time.sleep(.005)
if not release.exists():
    raise SystemExit(11)
print('writer released', flush=True)
"""
    leader = """
import pathlib, subprocess, sys, time
subprocess.Popen([sys.executable, '-c', sys.argv[1], *sys.argv[2:]], start_new_session=True)
deadline = time.monotonic() + 5
while not pathlib.Path(sys.argv[3]).exists() and time.monotonic() < deadline:
    time.sleep(.005)
if not pathlib.Path(sys.argv[3]).exists():
    raise SystemExit(10)
"""
    observed = []

    def observe(stdout, _stderr):
        # The writer emits a second line while the observer is still open.
        release.touch()
        status = reap()
        assert os.waitstatus_to_exitcode(status) == 0
        observed.append(stdout.read())

    result = run_child(
        [sys.executable, "-c", leader, writer, str(pid_file), str(ready), str(release)], timeout=5, observe=observe
    )
    assert result.returncode == 0
    assert observed == ["writer ready\n"]
    assert result.stdout == "writer ready\nwriter released\n"


@linux_only
@pytest.mark.parametrize("status", [0, 9], ids=["successful-leader", "failed-leader"])
def test_settlement_kills_same_group_survivors_and_preserves_leader_evidence(run_child, adopted_child, status):
    pid_file, reap = adopted_child
    leader = """
import pathlib, subprocess, sys
child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])
pathlib.Path(sys.argv[1]).write_text(str(child.pid))
print('leader finished', flush=True)
sys.exit(int(sys.argv[2]))
"""
    command = [sys.executable, "-c", leader, str(pid_file), str(status)]
    if status == 0:
        with pytest.raises(processes.LeakedProcesses) as raised:
            run_child(command, timeout=5)
        result = raised.value.result
        assert raised.value.survivors[0].startswith(pid_file.read_text() + " ")
    else:
        result = run_child(command, timeout=5)
        assert f"killed surviving same-group process(es): {pid_file.read_text()} " in result.stderr
    assert result.returncode == status
    assert result.stdout == "leader finished\n"
    assert os.waitstatus_to_exitcode(reap()) == -signal.SIGKILL


@pytest.mark.parametrize("status", [0, 9], ids=["successful-leader", "failed-leader"])
def test_unproven_settlement_never_passes_a_successful_leader(run_child, status):
    """A successful leader whose tree could not be shown empty fails; a failed one keeps its status."""
    command = [sys.executable, "-c", f"import sys; print('leader finished'); sys.exit({status})"]
    with patch.object(processes, "_settle", side_effect=RuntimeError("ps unavailable")):
        if status == 0:
            with pytest.raises(processes.UnsettledGroup, match=r"could not settle.*ps unavailable") as raised:
                run_child(command, timeout=5)
            result = raised.value.result
        else:
            result = run_child(command, timeout=5)
    assert result.returncode == status and result.stdout == "leader finished\n"
    assert "process cleanup failed: ps unavailable" in result.stderr


@linux_only
def test_legacy_watchdog_cli_times_out_with_partial_output(tmp_path, spawn, adopted_child):
    """The `FROZEN` Bash suites' watchdog adapter: status 124, partial output, no surviving group member."""
    pid_file, reap = adopted_child
    code = (
        "import pathlib, subprocess, sys, time; "
        "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)']); "
        "pathlib.Path(sys.argv[1]).write_text(str(child.pid)); "
        "print('partial response', end='', flush=True); "
        "print('diagnostic before stall', file=sys.stderr, flush=True); time.sleep(60)"
    )
    helper = REPO_ROOT / "tests/lib/process_watchdog.py"
    command = [sys.executable, helper, "--timeout", "0.2", "--", sys.executable, "-c", code, pid_file]
    result = spawn.run(command, cwd=tmp_path, env=case_environment(tmp_path / "env"), timeout=15)
    assert result.returncode == 124
    assert "partial response" in result.stdout
    assert "diagnostic before stall" in result.stderr
    assert "external watchdog expired after 0.2 seconds" in result.stderr
    assert "cleanup failed" not in result.stderr
    assert os.waitstatus_to_exitcode(reap()) == -signal.SIGKILL


@pytest.mark.parametrize("timeout", [0, -1, float("inf"), float("nan")])
def test_invalid_timeout_does_not_launch(run_child, timeout):
    with (
        patch.object(processes.subprocess, "Popen", side_effect=AssertionError("invalid timeout reached Popen")),
        pytest.raises(ValueError, match="process timeout must be None or finite and positive"),
    ):
        run_child([sys.executable], timeout=timeout)


def test_interrupted_command_carries_its_captured_output(tmp_path, run_child, monkeypatch):
    marker = tmp_path / "printed"
    original = subprocess.Popen.wait
    interrupted = []

    def wait(self, timeout=None):
        if interrupted:
            return original(self, timeout=timeout)
        interrupted.append(self.pid)
        wait_until(marker.exists, "the child to print", timeout=10, interval=0.01)
        raise KeyboardInterrupt

    monkeypatch.setattr(subprocess.Popen, "wait", wait)
    code = (
        "import pathlib, sys, time; print('evidence ' + 'before interrupt', flush=True); "
        "pathlib.Path(sys.argv[1]).touch(); time.sleep(30)"
    )
    with pytest.raises(KeyboardInterrupt) as raised:
        run_child([sys.executable, "-c", code, str(marker)], timeout=30)
    assert "evidence before interrupt" in raised.value.output


@pytest.fixture
def run_json(tmp_path, spawn):
    return partial(spawn.run_json, cwd=tmp_path, env=case_environment(tmp_path / "env"), scratch=tmp_path, timeout=5)


def _writes(data):
    return [sys.executable, "-c", f"import sys; sys.stdout.buffer.write({data!r}); sys.exit(int(sys.argv[1]))"]


@pytest.mark.parametrize("status", [0, 3])
def test_json_command_decodes_exact_stdout_beyond_the_returned_tail(run_json, status):
    body = "z" * (1024 * 1024 + 128)
    code = f"import json, sys; print(json.dumps({{'body': 'z' * {len(body)}}})); sys.exit({status})"
    result, value = run_json([sys.executable, "-c", code])
    # The caller judges the exit status; the receipt keeps it beside the decoded value.
    assert result.returncode == status
    assert len(result.stdout) < len(body)
    assert value == {"body": body}


@pytest.mark.parametrize(
    "stdout",
    [
        pytest.param(b'{"label":"\xff"}\n', id="invalid-utf8"),
        pytest.param(b'{"n":1,"n":2}\n', id="duplicate-member"),
        pytest.param(b'{"n":1}\n{"n":2}\n', id="second-value"),
        pytest.param(b"", id="empty"),
    ],
)
def test_json_command_rejects_stdout_that_is_not_one_strict_value(run_json, stdout):
    with pytest.raises(processes.InvalidJsonOutput, match="invalid JSON stdout") as raised:
        run_json([*_writes(stdout), "7"])
    # Callers that record evidence before decoding still receive the receipt.
    assert raised.value.result.returncode == 7


@linux_only
def test_descendant_in_its_own_session_is_outside_group_settlement(run_child, adopted_child):
    # Beam daemons start with setsid; `run` owns only the leader's process group.
    pid_file, reap = adopted_child
    leader = """
import pathlib, subprocess, sys
child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], start_new_session=True)
pathlib.Path(sys.argv[1]).write_text(str(child.pid))
"""
    result = run_child([sys.executable, "-c", leader, str(pid_file)], timeout=5)
    assert (result.returncode, result.stderr) == (0, "")
    assert processes.Process.of(int(pid_file.read_text())).running(), "run settled a process outside its group"
    assert os.waitstatus_to_exitcode(reap(force=True)) == -signal.SIGKILL


def _reap_recorded(pid_file):
    if pid_file.exists():
        with contextlib.suppress(psutil.NoSuchProcess):
            process = psutil.Process(int(pid_file.read_text()))
            process.kill()
            psutil.wait_procs([process], timeout=5)


@pytest.mark.on("windows")
@pytest.mark.parametrize("status", [0, 9], ids=["successful-leader", "failed-leader"])
def test_settlement_kills_job_survivors_and_preserves_leader_evidence(run_child, tmp_path, status):
    """The job counterpart of group settlement. *Catches* a descendant that runs outside the job (it
    holds the leader's output, so collection would also wait for it) and a successful leader that
    passes with a live descendant."""
    pid_file = tmp_path / "holder.pid"
    leader = """
import pathlib, subprocess, sys
holder = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])
pathlib.Path(sys.argv[1]).write_text(str(holder.pid))
print('leader finished', flush=True)
sys.exit(int(sys.argv[2]))
"""
    command = [sys.executable, "-c", leader, str(pid_file), str(status)]
    try:
        if status == 0:
            with pytest.raises(processes.LeakedProcesses) as raised:
                run_child(command, timeout=5)
            result = raised.value.result
            assert raised.value.survivors[0].startswith(pid_file.read_text() + " ")
        else:
            result = run_child(command, timeout=5)
            assert f"killed surviving same-job process(es): {pid_file.read_text()} " in result.stderr
        assert (result.returncode, result.stdout) == (status, "leader finished\n")
        assert not psutil.pid_exists(int(pid_file.read_text())), "settlement left the holder running"
    finally:
        _reap_recorded(pid_file)


@pytest.mark.on("windows")
def test_timeout_kills_the_windows_tree_and_keeps_partial_output(run_child, tmp_path):
    pid_file = tmp_path / "descendant.pid"
    code = """
import pathlib, subprocess, sys, time
child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])
pathlib.Path(sys.argv[1]).write_text(str(child.pid))
print('partial response', end='', flush=True)
print('diagnostic before stall', file=sys.stderr, flush=True)
time.sleep(60)
"""
    try:
        with pytest.raises(subprocess.TimeoutExpired) as raised:
            run_child([sys.executable, "-c", code, pid_file], timeout=2)
        assert "partial response" in raised.value.output
        assert "diagnostic before stall" in raised.value.stderr
        assert not psutil.pid_exists(int(pid_file.read_text())), "the timeout left a tree member running"
    finally:
        _reap_recorded(pid_file)


# A Windows child stays suspended until its job holds it, so it cannot exit first.
@pytest.mark.on("posix")
def test_a_child_that_exits_before_it_is_identified_is_still_recorded(run_child, monkeypatch):
    """*Catches* recording only children still running, which lets `inprocess` tests pass by timing."""
    popen = subprocess.Popen

    def exited_and_reaped(*args, **kwargs):
        proc = popen(*args, **kwargs)
        proc.wait()
        return proc

    monkeypatch.setattr(subprocess, "Popen", exited_and_reaped)
    before = len(processes.started)
    assert run_child([sys.executable, "-c", ""], timeout=10).returncode == 0
    assert len(processes.started) == before + 1


def test_kill_active_interrupts_then_kills_a_run_waiting_in_another_thread(run_child, tmp_path):
    """*Catches* an interrupted runner that waits out its steps' deadlines, or kills a step before
    it can clean up (pytest tears down fixtures on SIGINT)."""
    cleaned, polite_ready, ignoring_ready = tmp_path / "cleaned", tmp_path / "polite", tmp_path / "ignoring"
    # Each child says when its interrupt handling is in place; an interrupt before that tests nothing.
    code = (
        "import pathlib, sys, time\n"
        "try:\n    pathlib.Path(sys.argv[2]).touch()\n    time.sleep(60)\n"
        "except KeyboardInterrupt:\n    pathlib.Path(sys.argv[1]).touch()\n    sys.exit(130)\n"
    )
    stubborn = (
        "import pathlib, signal, sys, time\n"
        "signal.signal(signal.SIGINT, signal.SIG_IGN)\npathlib.Path(sys.argv[1]).touch()\ntime.sleep(60)\n"
    )
    with ThreadPoolExecutor(2) as pool:
        polite = pool.submit(run_child, [sys.executable, "-c", code, cleaned, polite_ready], timeout=60)
        ignoring = pool.submit(run_child, [sys.executable, "-c", stubborn, ignoring_ready], timeout=60)
        wait_until(
            lambda: len(processes._active) == 2 and polite_ready.exists() and ignoring_ready.exists(),
            "both runs to start",
            timeout=10,
        )
        processes.kill_active(grace=2)
        status = polite.result(timeout=15).returncode
        assert status == 130 if os.name == "posix" else status != 0
        assert ignoring.result(timeout=15).returncode != 0
    assert cleaned.exists() == (os.name == "posix")
    assert not processes._active
