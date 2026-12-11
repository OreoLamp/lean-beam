# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The one owner of starting, observing and ending test processes.

`run` runs a command to completion under a deadline and returns bounded output; `Owned` starts a
long-lived child the caller talks to. Both own the child's process tree: on POSIX the child leads
its own process group, and no member may outlive it. Every start's PID is recorded in `started`,
which the `guards` plugin reads to hold each case to its level. A `Process` names a PID together with
its creation time, so a reused PID is never mistaken for, or signalled as, the process observed.

Tests reach this module through the `spawn` fixture, which is what makes a case `process` level.
"""

from __future__ import annotations

import contextlib
import io
import math
import os
import signal
import subprocess
import tempfile
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import TextIO

import psutil

from .json_wire import decode_json

# How long a process tree may take to exit once its owner is done with it: an installed owner's
# daemon and backends after the owner exits, or a group after its leader.
SETTLE_SECONDS = 15.0
_SIGNALS = ("SIGINT", "SIGTERM", "SIGHUP")


def _live(pid, start=None):
    """The running `psutil.Process` for `pid` (created at `start`, if given), else None."""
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


# The PID of every process this module started, in order, including ones that already exited.
started: list[int] = []
# Trees `run` is waiting on, so an interrupted caller can kill them from another thread.
_active: set[subprocess.Popen] = set()


def kill_active(grace=10.0):
    """Interrupt every tree `run` is waiting on, then kill what has not exited after `grace` seconds.

    For an interrupted `beam-test`: its children lead their own sessions, so a terminal interrupt
    reaches only the runner, whose worker threads would otherwise wait out each step's deadline.
    On POSIX each group gets SIGINT first, so pytest can tear down its fixtures, which stop the
    daemons tests started in their own sessions. Each such `run` then returns the exit status.
    """
    waiting = list(_active)
    if os.name == "posix":
        for proc in waiting:
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(proc.pid, signal.SIGINT)
        deadline = time.monotonic() + grace
        while any(proc.poll() is None for proc in waiting) and time.monotonic() < deadline:
            time.sleep(0.05)
    for proc in waiting:
        if proc.poll() is None:
            with contextlib.suppress(OSError, RuntimeError, subprocess.TimeoutExpired):
                _kill_tree(proc)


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


def marked_processes(marker, name):
    """Running processes, other than this one, whose environment sets `name=marker`."""
    found = set()
    for process in psutil.process_iter():
        if process.pid == os.getpid():
            continue
        with contextlib.suppress(psutil.Error):
            if process.environ().get(name) == marker and process.status() != psutil.STATUS_ZOMBIE:
                found.add(process)
    return found


def still_running(processes, timeout=None):
    """Wait up to `timeout` (default: the settle window) seconds for `processes` to exit; return those still running."""
    deadline = time.monotonic() + (SETTLE_SECONDS if timeout is None else timeout)
    while True:
        running = [process for process in processes if process.running()]
        if not running or time.monotonic() >= deadline:
            return running
        time.sleep(0.02)


class UnsettledGroup(RuntimeError):
    """A successful leader's process group was not shown to be empty; `result` keeps its receipt."""

    def __init__(self, result, message):
        super().__init__(message)
        self.result = result


class LeakedProcesses(UnsettledGroup):
    """A successful leader left same-group processes running; they were killed."""

    def __init__(self, result, survivors):
        super().__init__(
            result,
            f"{len(survivors)} same-group process(es) outlived the successful leader and were killed: "
            + ", ".join(survivors),
        )
        self.survivors = survivors


def _group_members(pgid):
    """Live members of a POSIX process group, as `PID name` strings."""
    members = []
    for process in psutil.process_iter(["pid", "name", "status"]):
        with contextlib.suppress(OSError, psutil.Error):
            if process.info["status"] != psutil.STATUS_ZOMBIE and os.getpgid(process.info["pid"]) == pgid:
                members.append(f"{process.info['pid']} {process.info['name'] or '?'}")
    return members


def _await_group_exit(pgid, deadline=5.0):
    end = time.monotonic() + deadline
    while remaining := _group_members(pgid):
        if time.monotonic() >= end:
            raise RuntimeError(f"same-group processes survived SIGKILL: {', '.join(remaining)}")
        time.sleep(0.02)


def _settle_group(pgid):
    """Kill same-group processes that outlived the reaped leader; return the survivors found.

    A live member keeps the leader's PID reserved as its group ID, so signalling the group cannot
    reach an unrelated process.
    """
    survivors = _group_members(pgid)
    if survivors:
        with contextlib.suppress(ProcessLookupError):
            os.killpg(pgid, signal.SIGKILL)
        _await_group_exit(pgid)
    return survivors


def _kill_tree(proc):
    """Kill `proc` and everything below it, then reap `proc`."""
    if os.name == "posix":
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(proc.pid, signal.SIGKILL)
        proc.wait(timeout=5)
        _await_group_exit(proc.pid)
        return
    below = descendants(proc.pid)
    if proc.poll() is None:
        proc.kill()
    proc.wait(timeout=5)
    for process in below:
        process.kill()
    if survivors := still_running(below, 5):
        raise RuntimeError(f"processes survived kill: {[process.pid for process in survivors]}")


def _reset_signals():
    for name in _SIGNALS:
        signal.signal(getattr(signal, name), signal.SIG_DFL)


def _popen_options(reset_signals):
    options = {"start_new_session": os.name == "posix"}
    if reset_signals and os.name == "posix":
        # Only ignored dispositions survive `exec`; reset them so a signal can end the child.
        options["preexec_fn"] = _reset_signals
    return options


def _read_at(stream, count, offset):
    if hasattr(os, "pread"):
        return os.pread(stream.fileno(), count, offset)
    stream.seek(offset)
    return stream.read(count)


def _tail(stream, limit=1024 * 1024):
    end = os.fstat(stream.fileno()).st_size
    start = max(0, end - limit)
    text = _read_at(stream, end - start, start).decode("utf-8", errors="replace")
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    return ("[earlier output omitted]\n" if start else "") + text


class _SnapshotReader(io.RawIOBase):
    """Expose only bytes present when the leader settled, even if a descendant keeps writing."""

    def __init__(self, source):
        super().__init__()
        self._source = source
        self._end = os.fstat(source.fileno()).st_size
        self._position = 0

    def readable(self):
        return True

    def readinto(self, buffer):
        remaining = self._end - self._position
        if remaining <= 0:
            return 0
        chunk = _read_at(self._source, min(len(buffer), remaining), self._position)
        buffer[: len(chunk)] = chunk
        self._position += len(chunk)
        return len(chunk)


def _observe(observer, out, err):
    if observer is None:
        return

    def text(stream):
        return io.TextIOWrapper(io.BufferedReader(_SnapshotReader(stream)), encoding="utf-8", errors="replace")

    with text(out) as output, text(err) as diagnostic:
        observer(output, diagnostic)


def run(
    command,
    *,
    timeout: float | None,
    cwd=None,
    env=None,
    scratch=None,
    input: bytes | None = None,
    reset_signals=False,
    observe: Callable[[TextIO, TextIO], None] | None = None,
):
    """Run `command` to completion; return its exit status and bounded output tails.

    Output goes to unnamed files under `scratch` (default: the system temporary directory), so a
    descendant holding stdout or stderr cannot block collection. On timeout or interruption the
    tree is killed and the exception carries the tails as `output` and `stderr`. On POSIX no group
    member may outlive the leader: survivors are killed, and if the leader succeeded,
    `LeakedProcesses` is raised. `observe` sees the complete captures before the tails are
    returned; it reads `stream.buffer` for exact bytes. `reset_signals` gives the child default
    `SIGINT`, `SIGTERM` and `SIGHUP` dispositions even when this process ignores them.
    """
    if timeout is not None and (
        isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not math.isfinite(timeout) or timeout <= 0
    ):
        raise ValueError("process timeout must be None or finite and positive")
    command = [os.fspath(arg) for arg in command]
    with (
        tempfile.TemporaryFile(dir=scratch) as out,
        tempfile.TemporaryFile(dir=scratch) as err,
        tempfile.TemporaryFile(dir=scratch) as stdin,
    ):
        # Input comes from a file too, so a child that never reads it cannot block this process.
        if input is not None:
            stdin.write(input)
            stdin.seek(0)
        source = subprocess.DEVNULL if input is None else stdin
        proc = subprocess.Popen(
            command, cwd=cwd, env=env, stdin=source, stdout=out, stderr=err, **_popen_options(reset_signals)
        )
        started.append(proc.pid)
        _active.add(proc)
        try:
            proc.wait(timeout=timeout)
        except BaseException as failure:
            note = ""
            try:
                _kill_tree(proc)
            except (OSError, RuntimeError, subprocess.TimeoutExpired) as cleanup:
                note = f"\nprocess cleanup failed: {cleanup}\n"
            if isinstance(failure, subprocess.TimeoutExpired):
                try:
                    _observe(observe, out, err)
                except Exception as observation_error:
                    note += f"\noutput observation failed: {observation_error}\n"
            # Interrupted callers report the same bounded evidence as timed-out ones.
            failure.output = _tail(out)
            failure.stderr = _tail(err) + note
            raise
        finally:
            _active.discard(proc)
        note, survivors, settle_error = "", [], None
        if os.name == "posix":
            try:
                survivors = _settle_group(proc.pid)
            except (OSError, RuntimeError) as cleanup:
                settle_error = cleanup
                note = f"\nprocess cleanup failed: {cleanup}\n"
        _observe(observe, out, err)
        if survivors and proc.returncode != 0:
            note += f"\nkilled surviving same-group process(es): {', '.join(survivors)}\n"
        result = subprocess.CompletedProcess(command, proc.returncode, _tail(out), _tail(err) + note)
        if survivors and proc.returncode == 0:
            raise LeakedProcesses(result, survivors)
        if settle_error is not None and proc.returncode == 0:
            raise UnsettledGroup(result, f"could not settle the leader's process group: {settle_error}")
        return result


class InvalidJsonOutput(ValueError):
    """A command's stdout was not exactly one strict JSON value; `result` keeps its receipt."""

    def __init__(self, result):
        super().__init__(f"invalid JSON stdout: {result!r}")
        self.result = result


def run_json(command, *, timeout, **options):
    """`run` a command and decode its complete stdout as one strict JSON value."""
    stdout = b""

    def observe(out, _err):
        nonlocal stdout
        stdout = out.buffer.read()

    result = run(command, timeout=timeout, observe=observe, **options)
    try:
        return result, decode_json(stdout)
    except ValueError as error:
        raise InvalidJsonOutput(result) from error


class Owned(subprocess.Popen):
    """A started child whose tree this test owns: closing kills whatever of it still runs.

    Takes `subprocess.Popen`'s arguments plus `reset_signals`; the child leads its own POSIX
    process group. Use it as a context manager, or call `close`.
    """

    def __init__(self, command, *, reset_signals=False, **options):
        command = [os.fspath(arg) for arg in command]
        super().__init__(command, **_popen_options(reset_signals), **options)
        started.append(self.pid)

    def close(self):
        """Kill the tree unless it already exited, reap the child and close its pipes."""
        try:
            if self.poll() is None or os.name == "posix":
                _kill_tree(self)
        finally:
            for stream in (self.stdin, self.stdout, self.stderr):
                if stream is not None:
                    with contextlib.suppress(OSError):
                        stream.close()

    def __exit__(self, *exc):
        self.close()
        return False
