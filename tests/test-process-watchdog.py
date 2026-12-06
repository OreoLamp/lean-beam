#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Exercise the watchdog through real child processes, including inherited output."""

import os
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from beam_test import process_watchdog as watchdog
from beam_test.test_env import prepare_legacy_python

if __name__ == "__main__":
    prepare_legacy_python()


HELPER = Path(__file__).parent / "lib" / "process_watchdog.py"


def kill_fixture_process(pid):
    # Call only with the fresh PID recorded by an owned fixture.
    if os.name == "posix":
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    else:
        subprocess.run(
            ["taskkill", "/PID", str(pid), "/T", "/F"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=False,
        )


class ProcessWatchdog(unittest.TestCase):
    def run_python(self, code, timeout=5):
        return watchdog.run_with_watchdog([sys.executable, "-c", code], timeout=timeout)

    def test_success_keeps_stdout_and_diagnostic_stderr(self):
        result = self.run_python("import sys; print('ok'); print('diagnostic', file=sys.stderr)")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "ok\n")
        self.assertEqual(result.stderr, "diagnostic\n")

    def test_nonzero_exit_is_preserved(self):
        result = self.run_python("import sys; print('failure', file=sys.stderr); sys.exit(7)")
        self.assertEqual(result.returncode, 7)
        self.assertIn("failure", result.stderr)

    def test_output_capture_is_bounded(self):
        result = self.run_python("print('x' * (2 * 1024 * 1024)); print('retained tail')")
        self.assertLess(len(result.stdout), 1024 * 1024 + 100)
        self.assertTrue(result.stdout.endswith("retained tail\n"))

    def test_observer_sees_full_output_before_bounded_tail(self):
        observed = []
        result = watchdog.run_with_watchdog(
            [sys.executable, "-c", "print('x' * (2 * 1024 * 1024)); print('retained tail')"],
            timeout=5,
            observe=lambda stdout, stderr: observed.append(stdout.read()),
        )
        self.assertGreater(len(observed[0]), 2 * 1024 * 1024)
        self.assertTrue(observed[0].endswith("retained tail\n"))
        self.assertLess(len(result.stdout), 1024 * 1024 + 100)
        self.assertTrue(result.stdout.endswith("retained tail\n"))

    def test_observer_buffer_keeps_exact_bytes_that_tails_normalize(self):
        observed = []
        result = watchdog.run_with_watchdog(
            [sys.executable, "-c", r"import sys; sys.stdout.buffer.write(b'\xff\r\n')"],
            timeout=5,
            observe=lambda stdout, stderr: observed.append(stdout.buffer.read()),
        )
        self.assertEqual(observed, [b"\xff\r\n"])
        self.assertEqual(result.stdout, "�\n")

    def test_none_timeout_is_unbounded_and_explicit_scratch_is_used(self):
        with tempfile.TemporaryDirectory(prefix="beam-watchdog-scratch-") as directory:
            popen = subprocess.Popen

            def check_regular_capture(*args, **kwargs):
                # Only the leader's output is captured; the group-settlement `ps` probe uses pipes.
                if args[0][0] == sys.executable:
                    self.assertTrue(stat.S_ISREG(os.fstat(kwargs["stdout"].fileno()).st_mode))
                    self.assertTrue(stat.S_ISREG(os.fstat(kwargs["stderr"].fileno()).st_mode))
                return popen(*args, **kwargs)

            with patch.object(watchdog.subprocess, "Popen", side_effect=check_regular_capture):
                result = watchdog.run_with_watchdog(
                    [sys.executable, "-c", "import time; time.sleep(.1); print('done')"],
                    timeout=None,
                    scratch=directory,
                )
        self.assertEqual(result.stdout, "done\n")

    def test_scratch_uses_owned_root_or_approved_tmp_not_ambient_tmpdir(self):
        with tempfile.TemporaryDirectory(prefix="beam-watchdog-owned-") as directory:
            root = Path(directory)
            owned_tmp = root / "tmp"
            ambient_tmp = root / "ambient"
            owned_tmp.mkdir()
            ambient_tmp.mkdir()
            with patch.dict(
                os.environ,
                {"BEAM_TEST_ENV_ROOT": str(root), "BEAM_TEST_TMP_ROOT": str(ambient_tmp), "TMPDIR": str(ambient_tmp)},
            ):
                self.assertEqual(watchdog._scratch_directory(None), owned_tmp)
            with patch.dict(os.environ, {"TMPDIR": str(ambient_tmp), "BEAM_TEST_TMP_ROOT": ""}, clear=True):
                self.assertEqual(watchdog._scratch_directory(None), Path("/tmp"))

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux subreaper check")
    def test_observer_stops_at_snapshot_with_successful_inherited_writer(self):
        child_code = """
import os,sys,time
print('writer ready', flush=True)
open(sys.argv[1], 'w').write(str(os.getpid()))
deadline = time.monotonic() + 1.2
while time.monotonic() < deadline:
    os.write(1, b'x' * 4096)
    time.sleep(.002)
"""
        leader_code = """
import os,subprocess,sys,time
child_code = CHILD_CODE
subprocess.Popen([sys.executable,'-c',child_code,sys.argv[1]], start_new_session=True)
deadline=time.monotonic()+3
while not os.path.exists(sys.argv[1]) and time.monotonic()<deadline:
    time.sleep(.01)
sys.exit(0 if os.path.exists(sys.argv[1]) else 10)
""".replace("CHILD_CODE", repr(child_code))
        fixture = r"""
import ctypes, os, signal, subprocess, sys, time
from beam_test.process_watchdog import run_with_watchdog

assert ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0  # PR_SET_CHILD_SUBREAPER
pid_file = sys.argv[1]
child_code = CHILD_CODE
leader_code = LEADER_CODE
observed = []
started = time.monotonic()
result = run_with_watchdog([sys.executable, '-c', leader_code, pid_file], timeout=5, observe=lambda out, err: observed.append(out.read()))
elapsed = time.monotonic() - started
assert result.returncode == 0, result
assert observed and 'writer ready' in observed[0], 'writer marker missing from capture snapshot'
assert elapsed < 0.8, elapsed
pid = int(open(pid_file).read())
deadline = time.monotonic() + 3
while time.monotonic() < deadline:
    try:
        waited, status = os.waitpid(pid, os.WNOHANG)
    except ChildProcessError:
        raise AssertionError('writer was not adopted by the fixture subreaper')
    if waited:
        assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0, status
        print('observer returned from fixed output snapshot')
        break
    time.sleep(.02)
else:
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)
    raise AssertionError('fixture did not reap its inherited writer')
""".replace("CHILD_CODE", repr(child_code)).replace("LEADER_CODE", repr(leader_code))
        with tempfile.TemporaryDirectory(prefix="beam-watchdog-snapshot-") as directory:
            pid_file = str(Path(directory) / "writer.pid")
            result = subprocess.run(
                [sys.executable, "-c", fixture, pid_file],
                cwd=Path(__file__).resolve().parent,
                capture_output=True,
                text=True,
                timeout=12,
                check=False,
            )
        self.assertEqual(result.returncode, 0, (result.stdout, result.stderr))
        self.assertIn("observer returned from fixed output snapshot", result.stdout)

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux subreaper check")
    def test_nonzero_leader_kills_same_group_descendants(self):
        fixture = r"""
import ctypes, os, signal, subprocess, sys, time
from beam_test.process_watchdog import run_with_watchdog

assert ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0  # PR_SET_CHILD_SUBREAPER
pid_file = sys.argv[1]
leader = """
        fixture += repr(
            "import subprocess, sys; "
            "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)']); "
            "open(sys.argv[1], 'w').write(str(child.pid)); "
            "print('leader failed', flush=True); sys.exit(9)"
        )
        fixture += r"""
result = run_with_watchdog([sys.executable, '-c', leader, pid_file], timeout=5)
assert result.returncode == 9, result
pid = int(open(pid_file).read())
deadline = time.monotonic() + 3
while time.monotonic() < deadline:
    try:
        waited, status = os.waitpid(pid, os.WNOHANG)
    except ChildProcessError:
        raise AssertionError('descendant was not adopted by the fixture subreaper')
    if waited:
        assert os.WIFSIGNALED(status) and os.WTERMSIG(status) == signal.SIGKILL, status
        print('same-group descendant was killed and reaped')
        break
    time.sleep(.02)
else:
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)
    raise AssertionError('watchdog left a same-group descendant running')
"""
        with tempfile.TemporaryDirectory(prefix="beam-watchdog-subreaper-") as directory:
            pid_file = str(Path(directory) / "descendant.pid")
            result = subprocess.run(
                [sys.executable, "-c", fixture, pid_file],
                cwd=Path(__file__).resolve().parent,
                capture_output=True,
                text=True,
                timeout=12,
                check=False,
            )
        self.assertEqual(result.returncode, 0, (result.stdout, result.stderr))
        self.assertIn("same-group descendant was killed and reaped", result.stdout)

    def test_success_does_not_wait_for_inherited_output_eof(self):
        with tempfile.TemporaryDirectory(prefix="beam-watchdog-inherited-") as directory:
            pid_file = Path(directory) / "holder.pid"
            code = f"""
import subprocess, sys
from pathlib import Path
holder = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], start_new_session=True)
Path({str(pid_file)!r}).write_text(str(holder.pid))
print('completed with inherited output')
"""
            try:
                result = self.run_python(code, timeout=2)
                self.assertEqual(result.returncode, 0)
                self.assertIn("completed with inherited output", result.stdout)
            finally:
                if pid_file.exists():
                    kill_fixture_process(int(pid_file.read_text()))

    def test_timeout_covers_inherited_pipes_and_partial_output(self):
        # Supervise the watchdog itself; files keep its descendants out of communicate().
        with tempfile.TemporaryDirectory(prefix="beam-watchdog-test-") as directory:
            root = Path(directory)
            pid_file = root / "descendant.pid"
            code = f"""
import subprocess, sys, time
from pathlib import Path
child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])
Path({str(pid_file)!r}).write_text(str(child.pid))
print('partial response', end='', flush=True)
print('diagnostic before stall', file=sys.stderr, flush=True)
time.sleep(60)
"""
            script = root / "child.py"
            script.write_text(code)
            try:
                with (root / "out").open("w+b") as out, (root / "err").open("w+b") as err:
                    result = subprocess.run(
                        [sys.executable, str(HELPER), "--timeout", "2", "--", sys.executable, str(script)],
                        stdout=out,
                        stderr=err,
                        timeout=15,
                    )
                    out.seek(0)
                    err.seek(0)
                    self.assertEqual(result.returncode, 124)
                    self.assertIn(b"partial response", out.read())
                    stderr = err.read()
                    self.assertIn(b"diagnostic before stall", stderr)
                    self.assertIn(b"external watchdog expired after 2 seconds", stderr)
                    self.assertNotIn(b"watchdog cleanup failed", stderr)
                pid = int(pid_file.read_text())
                deadline = time.monotonic() + 2
                while watchdog.process_is_running(pid) and time.monotonic() < deadline:
                    time.sleep(0.05)
                self.assertFalse(watchdog.process_is_running(pid), "watchdog left its descendant running")
            finally:
                if pid_file.exists():
                    kill_fixture_process(int(pid_file.read_text()))

    def test_invalid_timeout_does_not_launch(self):
        for timeout in (0, -1, float("inf"), float("nan")):
            with self.subTest(timeout=timeout), self.assertRaises(ValueError):
                self.run_python("raise AssertionError('must not run')", timeout)


if __name__ == "__main__":
    unittest.main()
