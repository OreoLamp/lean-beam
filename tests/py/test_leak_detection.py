# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The per-case marker scan that finds leaked orphans where no subreaper adopts them."""

import os
import subprocess
import sys

import psutil
import pytest
from beam_test.polling import wait_until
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
        marked = lambda: marked_processes(os.environ[CASE_MARKER])  # noqa: E731
        wait_until(lambda: orphan.pid in marked(), "the orphan to carry this case's marker", timeout=5, evidence=marked)
        assert orphan.pid not in marked_processes("another-case")
    finally:
        # On Linux the session subreaper adopted the orphan; psutil reaps it as this process's child.
        orphan.kill()
        psutil.wait_procs([orphan], timeout=5)
