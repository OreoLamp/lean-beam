# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Backstops for what a test leaves behind.

As a pytest plugin, `settled_resources` fails a test for processes, descriptors, threads or
temporary entries it left behind, killing the processes so they cannot hide in later tests'
baselines, and fails an `inprocess` test that started any process at all.

`Cleanliness` snapshots the places no test may write: the checkout (its Git status and `.beam/`)
and the host's real Beam locations (the default install root and command wrappers, a home
`.beam/`, and installed client skills). `beam-test` compares snapshots around a whole run;
the plugin does so around a pytest session that `beam-test` did not start.
"""

import contextlib
import ctypes
import os
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path

import psutil
import pytest

from . import REPO_ROOT, processes
from .cases import facts, under_runner
from .env import CASE_MARKER, case_environment, host, selected_elan_home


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
    """This process's descendants (on Linux including adopted orphans) and, where no subreaper
    adopts orphans, every process that inherited the case marker."""
    found = set()
    with contextlib.suppress(psutil.NoSuchProcess):
        found.update(psutil.Process().children(recursive=True))
    if sys.platform != "linux":
        found.update(processes.marked_processes(marker, CASE_MARKER))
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


def _leaked(before, marker):
    """Processes started since `before` that have not settled within the settle window."""
    deadline = time.monotonic() + processes.SETTLE_SECONDS
    while True:
        leaked = {process for process in _case_processes(marker) - before if not _settled(process)}
        if not leaked or time.monotonic() >= deadline:
            return sorted(leaked, key=lambda process: process.pid)
        time.sleep(0.05)


def _kill(found):
    """Kill and reap `found`; return those still running afterwards."""
    for process in found:
        with contextlib.suppress(psutil.NoSuchProcess):
            process.kill()
    psutil.wait_procs(found, timeout=5)
    return [process for process in found if not _settled(process)]


def _open_descriptors():
    if sys.platform != "linux":
        return set()
    # The directory used to enumerate FDs has already closed by the time its transient entry is read.
    descriptors = set()
    for name in os.listdir("/proc/self/fd"):
        with contextlib.suppress(FileNotFoundError):
            descriptors.add((int(name), os.readlink(f"/proc/self/fd/{name}")))
    return descriptors


@pytest.fixture
def spawn():
    """The process launcher (`beam_test.processes`). Requesting it makes a test `process` level."""
    return processes


@pytest.fixture
def execution_env(tmp_path):
    """An owned environment for the test's children; copy it before adding overrides."""
    return case_environment(tmp_path / "env")


@pytest.fixture(autouse=True)
def settled_resources(request, tmp_path_factory, monkeypatch):
    """Detect a test's leaks after its dependent fixtures tear down."""
    request.getfixturevalue("adopt_fixture_descendants")
    inprocess = facts(request.node)["level"] == "inprocess"
    # Automatic temporary files get their own directory, apart from the test's declared inputs.
    temp = tmp_path_factory.mktemp("ambient-temp")
    for name in ("TMPDIR", "TMP", "TEMP"):
        monkeypatch.setenv(name, str(temp))
    monkeypatch.setattr(tempfile, "tempdir", str(temp))
    marker = f"{os.getpid()}-{uuid.uuid4().hex}"
    monkeypatch.setenv(CASE_MARKER, marker)
    processes_before, fds_before = _case_processes(marker), _open_descriptors()
    starts_before = len(processes.started)
    threads_before = set(threading.enumerate())
    yield
    problems = []
    if inprocess and len(processes.started) > starts_before:
        problems.append(
            f"an inprocess test started processes {processes.started[starts_before:]}; request the `spawn` fixture"
        )
    if leaked := _leaked(processes_before, marker):
        # Killing a parent can orphan a child it started meanwhile; collect those as well.
        survivors = _kill(leaked)
        survivors += _kill(_leaked(processes_before, marker))
        problems.append(f"fixture processes still running (killed): {[process.pid for process in leaked]}")
        if survivors:
            problems.append(f"fixture processes survived kill: {[process.pid for process in survivors]}")
    if remaining := sorted(_open_descriptors() - fds_before):
        problems.append(f"file descriptors still open: {remaining}")
    if threads := set(threading.enumerate()) - threads_before:
        problems.append(f"threads still running: {sorted(thread.name for thread in threads)}")
    if leftovers := sorted(path.name for path in temp.iterdir()):
        problems.append(f"TMPDIR entries still present: {leftovers}")
    if problems:
        pytest.fail("\n".join(problems), pytrace=False)


# Paths a run may add that belong to the interpreter, pytest or ruff, not to any test.
_TOOL_STATE = frozenset({"__pycache__", ".pytest_cache", ".ruff_cache"})
# The checkout's own Lake output, which the run's build creates in a fresh checkout. A nested
# `.lake/`, such as a fixture project's, is still a test's write.
_RUN_BUILD = ".lake/"


def _real_locations(source):
    """The host's Beam locations: defaults of `scripts/install-beam.sh` and installed client skills."""
    home = source.get("USERPROFILE" if os.name == "nt" else "HOME")
    if not home:
        return []
    home = Path(home)
    config = Path(source.get("XDG_CONFIG_HOME") or home / ".config")
    return [
        Path(source.get("BEAM_INSTALL_ROOT") or home / ".local/share/beam"),
        *(
            Path(source.get("BEAM_BIN_HOME") or home / ".local/bin") / name
            for name in ("lean-beam", "lean-beam-mcp", "lean-beam-search")
        ),
        home / ".beam",
        Path(source.get("CODEX_HOME") or home / ".codex") / "skills/lean-beam",
        Path(source.get("CLAUDE_HOME") or home / ".claude") / "skills/lean-beam",
        home / ".agents/skills/lean-beam",
        config / "opencode/skills/lean-beam",
    ]


def _tree(path):
    """Every entry under `path`, with its type, size and modification time."""
    try:
        info = path.lstat()
    except FileNotFoundError:
        return {}
    entries = {".": (info.st_mode, info.st_size, info.st_mtime_ns)}
    if path.is_dir() and not path.is_symlink():
        for entry in path.rglob("*"):
            with contextlib.suppress(FileNotFoundError):
                stat = entry.lstat()
                entries[entry.relative_to(path).as_posix()] = (stat.st_mode, stat.st_size, stat.st_mtime_ns)
    return entries


def _toolchains(path):
    """The toolchains installed directly under `path`, without walking their contents. An entry that
    holds only Lake's default cache (`lake/`) is not one: Lake 4.34 keeps that cache under its own
    version's name, `leanprover--lean4---4.34.1`, beside the installed `leanprover--lean4---v4.34.1`."""
    try:
        return {entry.name for entry in path.iterdir() if not _only_lake_cache(entry)}
    except (FileNotFoundError, NotADirectoryError):
        return set()


def _only_lake_cache(entry):
    try:
        return {child.name for child in entry.iterdir()} == {"lake"}
    except OSError:
        return False


class Cleanliness:
    """A snapshot of the checkout's Git status and `.beam/` tree, of the host's real Beam locations,
    and of the toolchain names in the Elan store that cases reach (`selected_elan_home`).

    Not seen (a stated narrowing, see docs/TESTING.md): writes inside ignored directories such as
    `.lake/`, further edits to a file that was already dirty, and the Lake cache.
    """

    def __init__(self, repo=REPO_ROOT, source=None):
        self.repo = Path(repo)
        source = host() if source is None else source
        self.locations = [*_real_locations(source), self.repo / ".beam"]
        elan = selected_elan_home(source)
        self.toolchains = elan / "toolchains" if elan else None
        self.before = self._take()

    def _checkout(self):
        output = b""

        def observe(out, _err):
            nonlocal output
            output = out.buffer.read()

        with tempfile.TemporaryDirectory(prefix="beam-guard-") as root:
            status = processes.run(
                ["git", "status", "--porcelain=v1", "-z", "--ignored=matching", "--untracked-files=all"],
                cwd=self.repo,
                env=case_environment(Path(root)),
                timeout=60,
                observe=observe,
            )
        if status.returncode:
            raise RuntimeError(f"git status failed: {status.stderr.strip()}")
        entries, records = set(), iter(output.decode(errors="replace").split("\0"))
        for record in records:
            if record:
                entries.add(record[3:])
                # A rename or copy names its source in the next record.
                if any(code in "RC" for code in record[:2]):
                    next(records, None)
        return {
            entry for entry in entries if entry != _RUN_BUILD and _TOOL_STATE.isdisjoint(entry.rstrip("/").split("/"))
        }

    def _take(self):
        toolchains = _toolchains(self.toolchains) if self.toolchains else set()
        return self._checkout(), {str(location): _tree(location) for location in self.locations}, toolchains

    def changes(self):
        """What the run changed in the checkout's status, a real Beam location or the Elan store's
        toolchains since the snapshot."""
        checkout, real, toolchains = self._take()
        found = [f"checkout: {entry}" for entry in sorted(checkout - self.before[0])]
        found += [f"checkout: {entry} (no longer in git status)" for entry in sorted(self.before[0] - checkout)]
        found += [f"{self.toolchains}: {name}" for name in sorted(toolchains ^ self.before[2])]
        for location, entries in real.items():
            before = self.before[1][location]
            changed = sorted(name for name in entries.keys() | before.keys() if entries.get(name) != before.get(name))
            found += [f"{location}: {name}" for name in changed]
        return found


_CLEANLINESS = pytest.StashKey[Cleanliness]()


def pytest_sessionstart(session):
    if not under_runner(session.config):
        session.stash[_CLEANLINESS] = Cleanliness()


def pytest_sessionfinish(session):
    snapshot = session.stash.get(_CLEANLINESS, None)
    if snapshot is None or not (changes := snapshot.changes()):
        return
    message = "cleanliness guard: tests must write only under their own roots; the run changed:\n  "
    message += "\n  ".join(changes)
    reporter = session.config.pluginmanager.get_plugin("terminalreporter")
    if reporter is None:
        print(message, file=sys.stderr)
    else:
        reporter.write_line(message, red=True)
    # An interrupted, misused or crashed run keeps its own status.
    if session.exitstatus in (pytest.ExitCode.OK, pytest.ExitCode.NO_TESTS_COLLECTED):
        session.exitstatus = pytest.ExitCode.TESTS_FAILED
