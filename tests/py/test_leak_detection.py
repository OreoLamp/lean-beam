# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The per-case marker scan that finds leaked orphans where no subreaper adopts them."""

import os
import subprocess
import sys
import time

import psutil
import pytest
from beam_test.process_tree import CASE_MARKER, marked_processes

pytestmark = pytest.mark.unit


@pytest.mark.skipif(os.name != "posix", reason="POSIX sessions detach the orphan")
def test_an_orphan_in_its_own_session_is_found_by_the_case_marker(tmp_path):
    """The orphan's parent exits at once, so only its inherited marker connects it to the case."""
    pid_file = tmp_path / "orphan.pid"
    detach = (
        "import subprocess, sys; "
        "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], start_new_session=True); "
        f"open({str(pid_file)!r}, 'w').write(str(child.pid))"
    )
    subprocess.run([sys.executable, "-c", detach], check=True, timeout=10)
    orphan = psutil.Process(int(pid_file.read_text()))
    try:
        deadline = time.monotonic() + 5
        while orphan.pid not in (found := marked_processes(os.environ[CASE_MARKER])):
            assert time.monotonic() < deadline, found
            time.sleep(0.02)
        assert orphan.pid not in marked_processes("another-case")
    finally:
        # On Linux the session subreaper adopted the orphan; psutil reaps it as this process's child.
        orphan.kill()
        psutil.wait_procs([orphan], timeout=5)
