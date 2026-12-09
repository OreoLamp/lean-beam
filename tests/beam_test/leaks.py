# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Leak guards: what a case leaves running or open, and what a run adds to the checkout.

`tests/py/conftest.py` registers this module as a pytest plugin. After a case's fixtures tear down,
`settled_resources` fails it for processes, descriptors, threads, temporary entries or MCP roots it
left behind, and kills the processes so they cannot hide in later cases' baselines.
"""

import contextlib
import ctypes
import os
import subprocess
import sys
import tempfile
import threading
import time
import uuid

import psutil
import pytest

from . import REPO_ROOT
from .mcp_scenarios import LIVE_ENVIRONMENT_ROOTS
from .process_tree import CASE_MARKER, marked_processes
from .test_env import startup_environment

# How long a non-unit case's helpers may outlive it: an installed owner's daemon and backends once
# the owner exits, or a child that a fixture killed by its own signal cannot reap.
SETTLE_SECONDS = 5.0


@pytest.fixture(scope="session")
def adopt_fixture_descendants():
    """On Linux, become a child subreaper so orphaned fixture descendants stay visible here."""
    if sys.platform != "linux":
        yield
        return
    prctl = ctypes.CDLL(None, use_errno=True).prctl
    prctl.argtypes = (ctypes.c_int, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong)
    prctl.restype = ctypes.c_int
    pr_set_child_subreaper, pr_get_child_subreaper = 36, 37
    previous = ctypes.c_int()
    if prctl(pr_get_child_subreaper, ctypes.addressof(previous), 0, 0, 0) != 0:
        raise OSError(ctypes.get_errno(), "could not read child subreaper status")
    if prctl(pr_set_child_subreaper, 1, 0, 0, 0) != 0:
        raise OSError(ctypes.get_errno(), "could not adopt fixture descendants")
    try:
        yield
    finally:
        if prctl(pr_set_child_subreaper, previous.value, 0, 0, 0) != 0:
            raise OSError(ctypes.get_errno(), "could not restore child subreaper status")


def _case_processes(marker):
    """Processes a case may have started, identified by PID and creation time.

    These are this process's descendants (on Linux including the orphans it adopts) and, where no
    subreaper adopts orphans, every process that inherited the case marker.
    """
    found = set()
    with contextlib.suppress(psutil.NoSuchProcess):
        found.update(psutil.Process().children(recursive=True))
    if sys.platform != "linux":
        found.update(marked_processes(marker))
    return found


def _settled(process):
    """Whether `process` has exited. Reap it if it is an exited child of this process."""
    try:
        if process.is_running() and process.status() != psutil.STATUS_ZOMBIE:
            return False
    except psutil.NoSuchProcess:
        return True
    if os.name == "posix":
        with contextlib.suppress(ChildProcessError):
            os.waitpid(process.pid, os.WNOHANG)
    return True


def _leaked(before, marker, *, unit):
    """Processes started since `before` that have not settled.

    A unit case gets no allowance: any new process, even an exited child it never reaped, is a
    leak. Other cases' processes get `SETTLE_SECONDS` to exit.
    """
    deadline = time.monotonic() + (0 if unit else SETTLE_SECONDS)
    while True:
        started = _case_processes(marker) - before
        leaked = started if unit else {process for process in started if not _settled(process)}
        if not leaked or time.monotonic() >= deadline:
            return sorted(leaked, key=lambda process: process.pid)
        time.sleep(0.05)


def _kill(processes):
    """Kill and reap `processes`; return those still running afterwards."""
    for process in processes:
        with contextlib.suppress(psutil.NoSuchProcess):
            process.kill()
    psutil.wait_procs(processes, timeout=5)
    return [process for process in processes if not _settled(process)]


def _open_descriptors():
    if sys.platform != "linux":
        return set()
    # The directory used to enumerate FDs has already closed by the time its transient entry is read.
    descriptors = set()
    for name in os.listdir("/proc/self/fd"):
        with contextlib.suppress(FileNotFoundError):
            descriptors.add((int(name), os.readlink(f"/proc/self/fd/{name}")))
    return descriptors


@pytest.fixture(autouse=True)
def settled_resources(request, tmp_path_factory, monkeypatch):
    """Detect a case's leaks after its dependent fixtures tear down."""
    request.getfixturevalue("adopt_fixture_descendants")
    unit = request.node.get_closest_marker("unit") is not None
    # Automatic temporary files get their own directory, apart from the case's declared inputs.
    temp = tmp_path_factory.mktemp("ambient-temp")
    for name in ("TMPDIR", "TMP", "TEMP"):
        monkeypatch.setenv(name, str(temp))
    monkeypatch.setattr(tempfile, "tempdir", str(temp))
    marker = f"{os.getpid()}-{uuid.uuid4().hex}"
    monkeypatch.setenv(CASE_MARKER, marker)
    processes_before, fds_before = _case_processes(marker), _open_descriptors()
    threads_before = set(threading.enumerate())
    yield
    problems = []
    if leaked := _leaked(processes_before, marker, unit=unit):
        # Killing a parent can orphan a child it started meanwhile; collect those as well.
        survivors = _kill(leaked)
        survivors += _kill(_leaked(processes_before, marker, unit=False))
        problems.append(f"fixture processes still running (killed): {[process.pid for process in leaked]}")
        if survivors:
            problems.append(f"fixture processes survived kill: {[process.pid for process in survivors]}")
    if remaining := sorted(_open_descriptors() - fds_before):
        problems.append(f"file descriptors still open: {remaining}")
    if threads := set(threading.enumerate()) - threads_before:
        problems.append(f"threads still running: {sorted(thread.name for thread in threads)}")
    if leftovers := sorted(path.name for path in temp.iterdir()):
        problems.append(f"TMPDIR entries still present: {leftovers}")
    if roots := sorted(map(str, LIVE_ENVIRONMENT_ROOTS)):
        LIVE_ENVIRONMENT_ROOTS.clear()
        problems.append(f"MCP environment roots still present: {roots}")
    if problems:
        pytest.fail("\n".join(problems), pytrace=False)


# Paths a run may add that belong to the interpreter or to pytest itself, not to any case.
_TOOL_STATE = frozenset({"__pycache__", ".pytest_cache"})


def checkout_entries(root):
    """Checkout paths a run could add: git's status entries (ignored directories collapsed) and `.beam/`."""
    status = subprocess.run(
        ["git", "status", "--porcelain=v1", "-z", "--ignored=matching", "--untracked-files=all"],
        cwd=root,
        env=startup_environment(),
        capture_output=True,
        check=True,
        timeout=30,
    ).stdout
    entries = set()
    records = iter(status.split(b"\0"))
    for record in records:
        if not record:
            continue
        entries.add(record[3:].decode(errors="replace"))
        # A rename or copy names its source in the next record.
        if any(code in b"RC" for code in record[:2]):
            next(records, None)
    entries.update(path.relative_to(root).as_posix() for path in (root / ".beam").rglob("*"))
    return {entry for entry in entries if _TOOL_STATE.isdisjoint(entry.rstrip("/").split("/"))}


_CHECKOUT_BEFORE = pytest.StashKey[set]()


def pytest_sessionstart(session):
    session.stash[_CHECKOUT_BEFORE] = checkout_entries(REPO_ROOT)


def pytest_sessionfinish(session):
    before = session.stash.get(_CHECKOUT_BEFORE, None)
    if before is None or not (added := sorted(checkout_entries(REPO_ROOT) - before)):
        return
    message = "checkout guard: the run added checkout paths; cases must write only under their own roots:\n  "
    message += "\n  ".join(added)
    reporter = session.config.pluginmanager.get_plugin("terminalreporter")
    if reporter is None:
        print(message, file=sys.stderr)
    else:
        reporter.write_line(message, red=True)
    # An interrupted, misused or crashed run keeps its own status.
    if session.exitstatus in (pytest.ExitCode.OK, pytest.ExitCode.NO_TESTS_COLLECTED):
        session.exitstatus = pytest.ExitCode.TESTS_FAILED
