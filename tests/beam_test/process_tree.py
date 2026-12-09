# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Process identities for installed-session cases.

A `Process` is a PID together with its creation time, so a case never mistakes a reused PID for
the process it observed, and never signals one. A zombie has exited: it counts as not running.
"""

import contextlib
import os
import time
from dataclasses import dataclass
from pathlib import Path

import psutil

# Set per case; a child environment inherits it, so a leaked orphan is found even where no subreaper
# adopts it.
CASE_MARKER = "BEAM_TEST_CASE_MARKER"


def _live(pid, start=None):
    """Return the running `psutil.Process` for `pid` (created at `start`, if given), else None."""
    try:
        process = psutil.Process(pid)
        if start is not None and process.create_time() != start:
            return None
        if process.status() == psutil.STATUS_ZOMBIE:
            return None
        return process
    except (psutil.NoSuchProcess, psutil.ZombieProcess):
        return None


@dataclass(frozen=True)
class Process:
    pid: int
    start: float

    @classmethod
    def of(cls, pid):
        """Identify a process that exists now; raise if it is already gone."""
        process = _live(pid)
        if process is None:
            raise ProcessLookupError(f"process {pid} does not exist")
        return cls(pid, process.create_time())

    def _process(self):
        return _live(self.pid, self.start)

    def running(self):
        return self._process() is not None

    def parent(self):
        """The parent PID while this process runs, else None."""
        process = self._process()
        if process is None:
            return None
        with contextlib.suppress(psutil.NoSuchProcess):
            return process.ppid()
        return None

    def executable(self):
        """The basename of this process's executable while it runs and is readable, else None."""
        process = self._process()
        if process is None:
            return None
        with contextlib.suppress(psutil.NoSuchProcess, psutil.ZombieProcess, psutil.AccessDenied):
            return Path(process.exe()).name or None
        return None

    def kill(self):
        """Kill only if this exact process still runs, and reap it if this process adopted it."""
        if (process := self._process()) is not None:
            with contextlib.suppress(psutil.NoSuchProcess):
                process.kill()
                if process.ppid() == os.getpid():
                    process.wait(timeout=5)

    @contextlib.contextmanager
    def paused(self):
        """Suspend this process for the block; resume it afterwards if it still runs."""
        process = self._process()
        if process is None:
            raise ProcessLookupError(f"process {self.pid} is not running")
        process.suspend()
        try:
            yield
        finally:
            if (process := self._process()) is not None:
                with contextlib.suppress(psutil.NoSuchProcess):
                    process.resume()


def descendants(pid):
    """Every running process below `pid`, identified while it runs."""
    root = _live(pid)
    if root is None:
        return []
    try:
        found = root.children(recursive=True)
    except psutil.NoSuchProcess:
        return []
    identified = []
    for process in found:
        with contextlib.suppress(psutil.NoSuchProcess, psutil.ZombieProcess):
            if process.status() != psutil.STATUS_ZOMBIE:
                identified.append(Process(process.pid, process.create_time()))
    return identified


def marked_processes(marker):
    """Running processes, other than this one, whose environment has `CASE_MARKER=marker`."""
    found = set()
    for process in psutil.process_iter():
        if process.pid == os.getpid():
            continue
        with contextlib.suppress(psutil.Error):
            if process.environ().get(CASE_MARKER) == marker and process.status() != psutil.STATUS_ZOMBIE:
                found.add(process)
    return found


def still_running(processes, timeout):
    """Wait up to `timeout` seconds for `processes` to exit; return those still running."""
    deadline = time.monotonic() + timeout
    while True:
        running = [process for process in processes if process.running()]
        if not running or time.monotonic() >= deadline:
            return running
        time.sleep(0.02)
