# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The per-test leak and level backstops, the orphan marker scan, and the cleanliness snapshot."""

import sys

import psutil
import pytest
from beam_test import processes
from beam_test.env import CASE_MARKER, case_environment, setting
from beam_test.guards import Cleanliness
from beam_test.polling import wait_until

pytest_plugins = ["pytester"]


@pytest.mark.on("posix")
def test_an_orphan_in_its_own_session_is_found_by_the_case_marker(tmp_path, spawn):
    """The orphan's parent exits at once, so only its inherited marker connects it to the test."""
    pid_file = tmp_path / "orphan.pid"
    detach = (
        "import subprocess, sys; "
        "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], start_new_session=True); "
        f"open({str(pid_file)!r}, 'w').write(str(child.pid))"
    )
    # The allowlist keeps the marker, as it does for every child.
    env = case_environment(tmp_path / "env")
    assert spawn.run([sys.executable, "-c", detach], env=env, timeout=10).returncode == 0
    orphan = psutil.Process(int(pid_file.read_text()))
    try:
        marked = lambda: spawn.marked_processes(setting(CASE_MARKER), CASE_MARKER)  # noqa: E731
        wait_until(lambda: orphan in marked(), "the orphan to carry this test's marker", timeout=5, evidence=marked)
        assert orphan not in spawn.marked_processes("another-test", CASE_MARKER)
    finally:
        # On Linux the session subreaper adopted the orphan; psutil reaps it as this process's child.
        orphan.kill()
        psutil.wait_procs([orphan], timeout=5)


LEAKING_TESTS = """
import os, subprocess, sys, tempfile
from pathlib import Path

from beam_test import processes

SLEEP = [sys.executable, "-c", "import time; time.sleep(60)"]


def record(name, pid):
    Path(os.environ["LEAK_PIDS"], name).write_text(str(pid))


def test_child_left_running(spawn):
    record("child", subprocess.Popen(SLEEP).pid)


def test_grandchild_left_running(spawn):
    start = (
        "import subprocess, sys; quiet = subprocess.DEVNULL; "
        "print(subprocess.Popen(sys.argv[1:], start_new_session=True, stdout=quiet, stderr=quiet).pid)"
    )
    pid = subprocess.run([sys.executable, "-c", start, *SLEEP], check=True, capture_output=True, text=True).stdout
    record("grandchild", int(pid))


def test_child_settles_within_allowance(spawn):
    subprocess.Popen([sys.executable, "-c", "import time; time.sleep(0.2)"])


def test_inprocess_test_starts_a_process():
    processes.run([sys.executable, "-c", "pass"], timeout=10)


def test_temporary_file_left_behind():
    tempfile.NamedTemporaryFile(delete=False).close()


def test_temporary_directory_is_shared_by_every_platform_variable():
    assert os.environ["TMP"] == os.environ["TEMP"] == os.environ["TMPDIR"] == tempfile.gettempdir()
"""


def test_settled_resources_fails_and_kills_what_a_test_leaves_behind(pytester, monkeypatch, tmp_path, spawn):
    """*Catches* a guard that misses grandchildren, gives no settle allowance, leaves leaks running,
    or lets an `inprocess` test start a process."""
    pids = tmp_path / "pids"
    pids.mkdir()
    monkeypatch.setenv("LEAK_PIDS", str(pids))
    monkeypatch.setattr(processes, "SETTLE_SECONDS", 1.0)
    pytester.makepyfile(LEAKING_TESTS)
    result = pytester.runpytest_inprocess("-p", "beam_test.cases", "-p", "beam_test.guards", "-p", "no:cacheprovider")
    result.assert_outcomes(passed=6, errors=4)
    output = result.stdout.str()
    for test, problem in [
        ("test_child_left_running", "fixture processes still running (killed)"),
        ("test_grandchild_left_running", "fixture processes still running (killed)"),
        ("test_inprocess_test_starts_a_process", "an inprocess test started processes"),
        ("test_temporary_file_left_behind", "TMPDIR entries still present"),
    ]:
        assert f"ERROR at teardown of {test}" in output, output
        assert problem in output, output
    for name in ("child", "grandchild"):
        pid = int((pids / name).read_text())
        assert not psutil.pid_exists(pid) or psutil.Process(pid).status() == psutil.STATUS_ZOMBIE, name


def test_cleanliness_reports_checkout_and_real_location_changes(tmp_path, spawn, monkeypatch):
    """*Catches* mangled rename records, an ambient `GIT_DIR` redirect, tool caches, the run's own
    build output or Lake's cache counted as writes, and a nested Lake output, a removed untracked
    file, a write to a real Beam location, a rewrite in the checkout's `.beam/`, or a new toolchain in
    the Elan store that cases reach going unseen."""
    repo, home = tmp_path / "repo", tmp_path / "home"
    repo.mkdir()
    env = case_environment(tmp_path / "env")

    def git(*args):
        config = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "maintenance.auto=false", "-c", "gc.auto=0"]
        result = spawn.run(["git", *config, *args], cwd=repo, env=env, timeout=30)
        assert result.returncode == 0, result.stderr

    git("init", "-q")
    (repo / ".gitignore").write_text(".pytest_cache/\n__pycache__/\n.beam/\n.lake/\n", encoding="utf-8")
    (repo / "old name.txt").write_text("tracked\n", encoding="utf-8")
    git("add", ".")
    git("commit", "-q", "-m", "base")
    (repo / "untracked.txt").write_text("", encoding="utf-8")
    (repo / ".beam/session").mkdir(parents=True)
    (repo / ".beam/session/state").write_text("", encoding="utf-8")
    # Only the XDG store exists, so it is the one cases reach.
    elan = home / ".local/share/elan/toolchains"
    (elan / "pinned").mkdir(parents=True)
    snapshot = Cleanliness(repo, source={"HOME": str(home), "USERPROFILE": str(home)})
    (repo / "untracked.txt").unlink()
    (elan / "auto-installed").mkdir()
    (elan / "leanprover--lean4---4.34.1/lake/cache").mkdir(parents=True)
    git("mv", "old name.txt", "new name.txt")
    (repo / ".beam/session/state").write_text("rewritten", encoding="utf-8")
    for path in [
        ".pytest_cache/v/cache/lastfailed",
        ".ruff_cache/0.17.6/cache",
        "pkg/__pycache__/m.pyc",
        ".lake/build/out",
        "fixture/.lake/build/out",
        ".beam/new",
        "added.txt",
    ]:
        (repo / path).parent.mkdir(parents=True, exist_ok=True)
        (repo / path).write_text("", encoding="utf-8")
    (home / ".local/bin").mkdir(parents=True)
    (home / ".local/bin/lean-beam").write_text("", encoding="utf-8")
    monkeypatch.setenv("GIT_DIR", str(tmp_path / "elsewhere"))
    assert snapshot.changes() == [
        "checkout: added.txt",
        "checkout: fixture/.lake/",
        "checkout: new name.txt",
        "checkout: untracked.txt (no longer in git status)",
        f"{elan}: auto-installed",
        f"{home / '.local/bin/lean-beam'}: .",
        f"{repo / '.beam'}: .",
        f"{repo / '.beam'}: new",
        f"{repo / '.beam'}: session/state",
    ]
