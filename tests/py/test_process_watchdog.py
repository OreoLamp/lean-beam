# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Watchdog output, status, deadlines, and process ownership contracts."""

import contextlib
import os
import signal
import stat
import subprocess
import sys
import time
from functools import partial
from pathlib import Path
from unittest.mock import Mock, patch

import pytest
from beam_test import process_watchdog as watchdog
from beam_test.test_env import prepare_execution_environment, startup_environment

pytestmark = pytest.mark.unit
linux_only = pytest.mark.skipif(sys.platform != "linux", reason="Linux subreaper contract")
HELPER = Path(__file__).resolve().parents[1] / "lib" / "process_watchdog.py"


@pytest.fixture
def run_child(tmp_path):
    return partial(watchdog.run_with_watchdog, cwd=tmp_path, env=startup_environment(), scratch=tmp_path)


@pytest.fixture
def adopted_child(tmp_path):
    """Reap the case's recorded Linux descendant, even if a watchdog assertion fails."""
    pid_file = tmp_path / "child.pid"
    settled = False

    def reap(*, force=False):
        nonlocal settled
        pid = int(pid_file.read_text())
        if force:
            with contextlib.suppress(ProcessLookupError):
                os.kill(pid, signal.SIGKILL)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            waited, status = os.waitpid(pid, os.WNOHANG)
            if waited == pid:
                settled = True
                return status
            time.sleep(0.01)
        pytest.fail(f"fixture could not reap owned child {pid}", pytrace=False)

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
        patch.object(watchdog.subprocess, "Popen", side_effect=check_regular_capture),
        patch.object(watchdog.tempfile, "TemporaryFile", wraps=watchdog.tempfile.TemporaryFile) as capture,
    ):
        run_child([sys.executable, "-c", "pass"], timeout=None)
    assert [call.kwargs["dir"] for call in capture.call_args_list] == [tmp_path, tmp_path]
    (wait,) = waits
    wait.assert_called_once_with(timeout=None)


@pytest.mark.skipif(os.name == "nt", reason="POSIX /tmp default")
def test_scratch_uses_owned_root_or_approved_tmp_not_ambient_tmpdir(tmp_path):
    owned_tmp = tmp_path / "tmp"
    ambient_tmp = tmp_path / "ambient"
    owned_tmp.mkdir()
    ambient_tmp.mkdir()
    with patch.dict(
        os.environ,
        {"BEAM_TEST_ENV_ROOT": str(tmp_path), "BEAM_TEST_TMP_ROOT": str(ambient_tmp), "TMPDIR": str(ambient_tmp)},
    ):
        assert watchdog._scratch_directory(None) == owned_tmp
    with patch.dict(os.environ, {"TMPDIR": str(ambient_tmp), "BEAM_TEST_TMP_ROOT": ""}, clear=True):
        assert watchdog._scratch_directory(None) == Path("/tmp")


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
        # The writer emits a second line while the watchdog's observer is still open.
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
        with pytest.raises(watchdog.LeakedProcesses) as raised:
            run_child(command, timeout=5)
        result = raised.value.result
        assert raised.value.survivors[0].startswith(pid_file.read_text() + " ")
    else:
        result = run_child(command, timeout=5)
        assert f"watchdog killed surviving same-group process(es): {pid_file.read_text()} " in result.stderr
    assert result.returncode == status
    assert result.stdout == "leader finished\n"
    assert os.waitstatus_to_exitcode(reap()) == -signal.SIGKILL


@pytest.mark.skipif(os.name != "posix", reason="POSIX process-group settlement")
@pytest.mark.parametrize("status", [0, 9], ids=["successful-leader", "failed-leader"])
def test_unproven_settlement_never_passes_a_successful_leader(run_child, status):
    """A successful leader whose group could not be shown empty fails; a failed one keeps its status."""
    command = [sys.executable, "-c", f"import sys; print('leader finished'); sys.exit({status})"]
    with patch.object(watchdog, "_settle_group", side_effect=RuntimeError("ps unavailable")):
        if status == 0:
            with pytest.raises(watchdog.UnsettledGroup, match=r"could not settle.*ps unavailable") as raised:
                run_child(command, timeout=5)
            result = raised.value.result
        else:
            result = run_child(command, timeout=5)
    assert result.returncode == status and result.stdout == "leader finished\n"
    assert "watchdog cleanup failed: ps unavailable" in result.stderr


@linux_only
def test_timeout_covers_inherited_pipes_partial_output_and_compatibility_cli(tmp_path, adopted_child):
    pid_file, reap = adopted_child
    code = (
        "import pathlib, subprocess, sys, time; "
        "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)']); "
        "pathlib.Path(sys.argv[1]).write_text(str(child.pid)); "
        "print('partial response', end='', flush=True); "
        "print('diagnostic before stall', file=sys.stderr, flush=True); time.sleep(60)"
    )
    script = tmp_path / "child.py"
    script.write_text(code)
    with (tmp_path / "out").open("w+b") as out, (tmp_path / "err").open("w+b") as err:
        result = subprocess.run(
            [sys.executable, str(HELPER), "--timeout", "0.2", "--", sys.executable, str(script), str(pid_file)],
            cwd=tmp_path,
            env=prepare_execution_environment(tmp_path / "watchdog-env"),
            stdout=out,
            stderr=err,
            timeout=15,
            check=False,
        )
        out.seek(0)
        err.seek(0)
        assert result.returncode == 124
        assert b"partial response" in out.read()
        stderr = err.read()
        assert b"diagnostic before stall" in stderr
        assert b"external watchdog expired after 0.2 seconds" in stderr
        assert b"watchdog cleanup failed" not in stderr
    pid = int(pid_file.read_text())
    assert not watchdog.process_is_running(pid), "watchdog left its same-group descendant running"
    assert os.waitstatus_to_exitcode(reap()) == -signal.SIGKILL


@pytest.mark.parametrize("timeout", [0, -1, float("inf"), float("nan")])
def test_invalid_timeout_does_not_launch(run_child, timeout):
    with (
        patch.object(watchdog.subprocess, "Popen", side_effect=AssertionError("invalid timeout reached Popen")),
        pytest.raises(ValueError, match="watchdog timeout must be None or finite and positive"),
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
        run_child([sys.executable, "-c", code, str(marker)], timeout=30)
    assert "evidence before interrupt" in raised.value.output


@pytest.fixture
def run_json(tmp_path):
    return partial(watchdog.run_json_command, cwd=tmp_path, env=startup_environment(), scratch=tmp_path, timeout=5)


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
    with pytest.raises(watchdog.InvalidJsonOutput, match="invalid JSON stdout") as raised:
        run_json([*_writes(stdout), "7"])
    # Callers that record evidence before decoding still receive the receipt.
    assert raised.value.result.returncode == 7


@linux_only
def test_descendant_in_its_own_session_is_outside_group_settlement(run_child, adopted_child):
    # Beam daemons start with setsid; the watchdog owns only the leader's process group.
    pid_file, reap = adopted_child
    leader = """
import pathlib, subprocess, sys
child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], start_new_session=True)
pathlib.Path(sys.argv[1]).write_text(str(child.pid))
"""
    result = run_child([sys.executable, "-c", leader, str(pid_file)], timeout=5)
    assert (result.returncode, result.stderr) == (0, "")
    assert watchdog.process_is_running(int(pid_file.read_text())), "watchdog settled a process outside its group"
    assert os.waitstatus_to_exitcode(reap(force=True)) == -signal.SIGKILL
