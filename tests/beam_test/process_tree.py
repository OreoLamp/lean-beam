# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Linux process identities for installed-session cases.

A `Process` is a PID together with its kernel start time, so a case never mistakes a reused PID for
the process it observed, and never signals one. A zombie has exited: it counts as not running.
"""

import os
import signal
import time
from dataclasses import dataclass
from pathlib import Path


def _stat(pid):
    """Return (state, parent PID, start time) of `pid`, or None once it is gone."""
    try:
        text = Path(f"/proc/{pid}/stat").read_text(encoding="ascii")
    except FileNotFoundError, ProcessLookupError:
        return None
    # The command name is parenthesized and may contain spaces or parentheses itself.
    fields = text.rpartition(")")[2].split()
    return fields[0], int(fields[1]), int(fields[19])


@dataclass(frozen=True)
class Process:
    pid: int
    start: int

    @classmethod
    def of(cls, pid):
        """Identify a process that exists now; raise if it is already gone."""
        stat = _stat(pid)
        if stat is None:
            raise ProcessLookupError(f"process {pid} does not exist")
        return cls(pid, stat[2])

    def running(self):
        stat = _stat(self.pid)
        return stat is not None and stat[2] == self.start and stat[0] != "Z"

    def parent(self):
        """The parent PID while this process runs, else None."""
        stat = _stat(self.pid)
        return stat[1] if stat is not None and stat[2] == self.start and stat[0] != "Z" else None

    def kill(self):
        """Send SIGKILL only if this exact process still runs."""
        if self.running():
            try:
                os.kill(self.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass


def children(pid):
    found = set()
    for path in Path(f"/proc/{pid}/task").glob("*/children"):
        try:
            found.update(map(int, path.read_text(encoding="ascii").split()))
        except FileNotFoundError, ProcessLookupError:
            continue
    return found


def descendants(pid):
    """Every running process below `pid`, identified while it runs."""
    found, pending = [], [pid]
    while pending:
        for child in sorted(children(pending.pop())):
            stat = _stat(child)
            if stat is not None and stat[0] != "Z":
                found.append(Process(child, stat[2]))
                pending.append(child)
    return found


def still_running(processes, timeout):
    """Wait up to `timeout` seconds for `processes` to exit; return those still running."""
    deadline = time.monotonic() + timeout
    while True:
        running = [process for process in processes if process.running()]
        if not running or time.monotonic() >= deadline:
            return running
        time.sleep(0.02)
