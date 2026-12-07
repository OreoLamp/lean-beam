#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""System-Python qualification of Windows watchdog handle and taskkill behavior."""

import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

from beam_test import process_watchdog as watchdog
from beam_test.test_env import prepare_legacy_python

if __name__ == "__main__":
    prepare_legacy_python()

HELPER = Path(__file__).parent / "lib" / "process_watchdog.py"


@unittest.skipUnless(os.name == "nt", "system-Python Windows qualification")
class WindowsProcessWatchdog(unittest.TestCase):
    def test_success_does_not_wait_for_inherited_output_handle(self):
        with tempfile.TemporaryDirectory(prefix="beam-watchdog-inherited-") as directory:
            pid_file = Path(directory) / "holder.pid"
            code = f"""
import subprocess, sys
from pathlib import Path
holder = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])
Path({str(pid_file)!r}).write_text(str(holder.pid))
print('completed with inherited output')
"""
            try:
                result = watchdog.run_with_watchdog([sys.executable, "-c", code], timeout=5)
                self.assertEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "completed with inherited output\n")
            finally:
                self._kill_tree(pid_file)

    def test_timeout_kills_windows_process_tree_and_keeps_partial_output(self):
        with tempfile.TemporaryDirectory(prefix="beam-watchdog-windows-") as directory:
            root = Path(directory)
            pid_file = root / "descendant.pid"
            code = """
import pathlib, subprocess, sys, time
child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])
pathlib.Path(sys.argv[1]).write_text(str(child.pid))
print('partial response', end='', flush=True)
print('diagnostic before stall', file=sys.stderr, flush=True)
time.sleep(60)
"""
            script = root / "child.py"
            script.write_text(code)
            try:
                with (root / "out").open("w+b") as out, (root / "err").open("w+b") as err:
                    result = subprocess.run(
                        [
                            sys.executable,
                            str(HELPER),
                            "--timeout",
                            "2",
                            "--",
                            sys.executable,
                            str(script),
                            str(pid_file),
                        ],
                        stdout=out,
                        stderr=err,
                        timeout=15,
                        check=False,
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
                self.assertFalse(watchdog.process_is_running(pid), "watchdog left a tree member running")
            finally:
                self._kill_tree(pid_file)

    def _kill_tree(self, pid_file):
        if not pid_file.exists():
            return
        pid = int(pid_file.read_text())
        result = subprocess.run(
            ["taskkill", "/PID", str(pid), "/T", "/F"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=False,
        )
        if result.returncode != 0:
            deadline = time.monotonic() + 2
            while watchdog.process_is_running(pid) and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertFalse(watchdog.process_is_running(pid), f"fixture left process {pid} running")


if __name__ == "__main__":
    unittest.main()
