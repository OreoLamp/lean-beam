# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The per-case leak guard, and the marker scan that finds orphans where no subreaper adopts them."""

import os
import subprocess
import sys

import psutil
import pytest
from beam_test import leaks
from beam_test.polling import wait_until
from beam_test.process_tree import CASE_MARKER, marked_processes
from beam_test.test_env import startup_environment

pytestmark = pytest.mark.unit
pytest_plugins = ["pytester"]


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
        wait_until(lambda: orphan in marked(), "the orphan to carry this case's marker", timeout=5, evidence=marked)
        assert orphan not in marked_processes("another-case")
    finally:
        # On Linux the session subreaper adopted the orphan; psutil reaps it as this process's child.
        orphan.kill()
        psutil.wait_procs([orphan], timeout=5)


LEAKING_CASES = """
import os, subprocess, sys, tempfile, time
from pathlib import Path

import pytest

SLEEP = [sys.executable, "-c", "import time; time.sleep(60)"]


def record(name, pid):
    Path(os.environ["LEAK_PIDS"], name).write_text(str(pid))


@pytest.mark.unit
def test_unit_child_left_running():
    record("child", subprocess.Popen(SLEEP).pid)


@pytest.mark.component
def test_component_grandchild_left_running():
    spawn = (
        "import subprocess, sys; quiet = subprocess.DEVNULL; "
        "print(subprocess.Popen(sys.argv[1:], start_new_session=True, stdout=quiet, stderr=quiet).pid)"
    )
    pid = subprocess.run([sys.executable, "-c", spawn, *SLEEP], check=True, capture_output=True, text=True).stdout
    record("grandchild", int(pid))


@pytest.mark.component
def test_component_child_settles_within_allowance():
    subprocess.Popen([sys.executable, "-c", "import time; time.sleep(0.2)"])


@pytest.mark.unit
def test_unit_temporary_file_left_behind():
    tempfile.NamedTemporaryFile(delete=False).close()


@pytest.mark.unit
def test_unit_temporary_directory_is_shared_by_every_platform_variable():
    assert os.environ["TMP"] == os.environ["TEMP"] == os.environ["TMPDIR"] == tempfile.gettempdir()
"""


def test_settled_resources_fails_and_kills_what_a_case_leaves_behind(pytester, monkeypatch, tmp_path):
    """*Catches* a guard that misses grandchildren, gives no settle allowance, or leaves leaks running."""
    pids = tmp_path / "pids"
    pids.mkdir()
    monkeypatch.setenv("LEAK_PIDS", str(pids))
    monkeypatch.setattr(leaks, "SETTLE_SECONDS", 1.0)
    pytester.makeini("[pytest]\nmarkers =\n    unit\n    component\n")
    pytester.makepyfile(LEAKING_CASES)
    result = pytester.runpytest_inprocess("-p", "beam_test.leaks", "-p", "no:cacheprovider")
    result.assert_outcomes(passed=5, errors=3)
    output = result.stdout.str()
    for case, problem in [
        ("test_unit_child_left_running", "fixture processes still running (killed)"),
        ("test_component_grandchild_left_running", "fixture processes still running (killed)"),
        ("test_unit_temporary_file_left_behind", "TMPDIR entries still present"),
    ]:
        assert f"ERROR at teardown of {case}" in output, output
        assert problem in output, output
    for name in ("child", "grandchild"):
        pid = int((pids / name).read_text())
        assert not psutil.pid_exists(pid) or psutil.Process(pid).status() == psutil.STATUS_ZOMBIE, name


def test_checkout_entries_follow_git_status_records_and_skip_tool_state(tmp_path, monkeypatch, require_host_tool):
    """*Catches* mangled rename records, ambient `GIT_DIR` redirection, and pytest's own cache as a case write."""
    require_host_tool("git", "checkout-guard")
    repo = tmp_path / "repo"
    repo.mkdir()

    def git(*args):
        subprocess.run(
            [
                "git",
                "-c",
                "user.name=t",
                "-c",
                "user.email=t@t",
                "-c",
                "maintenance.auto=false",
                "-c",
                "gc.auto=0",
                *args,
            ],
            cwd=repo,
            check=True,
            env=startup_environment(),
            capture_output=True,
            timeout=30,
        )

    git("init", "-q")
    (repo / ".gitignore").write_text(".pytest_cache/\n__pycache__/\n.beam/\n", encoding="utf-8")
    (repo / "old name.txt").write_text("tracked\n", encoding="utf-8")
    git("add", ".")
    git("commit", "-q", "-m", "base")
    git("mv", "old name.txt", "new name.txt")
    for path in [".pytest_cache/v/cache/lastfailed", "pkg/__pycache__/m.pyc", ".beam/session/state", "added.txt"]:
        (repo / path).parent.mkdir(parents=True, exist_ok=True)
        (repo / path).write_text("", encoding="utf-8")
    monkeypatch.setenv("GIT_DIR", str(tmp_path / "elsewhere"))
    assert leaks.checkout_entries(repo) == {
        "new name.txt",
        "added.txt",
        ".beam/",
        ".beam/session",
        ".beam/session/state",
    }
