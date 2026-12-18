# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The one owner of starting, observing and ending test processes.

`run` runs a command to completion under a deadline and returns bounded output; `Owned` starts a
long-lived child the caller talks to. Both own the child's tree before any of its code runs: on
POSIX the child leads its own process group, and on Windows it starts suspended until a Job Object
holds it. No member of that tree may outlive the child. A POSIX descendant that starts its own
session leaves the group; a Windows job keeps every descendant. Every start's PID is recorded in `started`,
which the `guards` plugin reads to hold each case to its level. A `Process` names a PID together with
its creation time, so a reused PID is never mistaken for, or signalled as, the process observed.

Tests reach this module through the `spawn` fixture, which is what makes a case `process` level.
"""

from __future__ import annotations

import contextlib
import io
import math
import os
import shlex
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

if os.name == "nt":
    import ctypes
    from ctypes import wintypes

# How long a process tree may take to exit once its owner is done with it: an installed owner's
# daemon and backends after the owner exits, or a group after its leader.
SETTLE_SECONDS = 15.0
# How long a killed tree may take to end.
_KILL_SECONDS = 5.0
_SIGNALS = ("SIGINT", "SIGTERM", "SIGHUP")


def _live(pid, start=None):
    """The running `psutil.Process` for `pid` (created at `start`, if given), else None.

    On Windows psutil still counts a terminated process whose PID the system lists, so the process's
    own handle decides first: it is signalled once the process has terminated. Holding it also keeps
    the PID from being reused while psutil reads it."""
    handle = _open_process(pid) if os.name == "nt" else None
    try:
        if handle is not None and _kernel32.WaitForSingleObject(handle, 0) == _WAIT_OBJECT_0:
            return None
        process = psutil.Process(pid)
        if start is not None and process.create_time() != start:
            return None
        if process.status() == psutil.STATUS_ZOMBIE:
            return None
        return process
    except (psutil.NoSuchProcess, psutil.ZombieProcess):
        return None
    finally:
        if handle is not None:
            _kernel32.CloseHandle(handle)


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
# Trees `run` is waiting on, each leader with its tree, so an interrupted caller can kill them from
# another thread.
_active: dict[subprocess.Popen, _Group | _Job] = {}


def kill_active(grace=10.0):
    """Interrupt every tree `run` is waiting on, then kill what has not exited after `grace` seconds.

    For an interrupted `beam-test`: its children lead their own sessions, so a terminal interrupt
    reaches only the runner, whose worker threads would otherwise wait out each step's deadline.
    On POSIX each group gets SIGINT first, so pytest can tear down its fixtures, which stop the
    daemons tests started in their own sessions. Each such `run` then returns the exit status.
    """
    waiting = list(_active.items())
    if os.name == "posix":
        for proc, _ in waiting:
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(proc.pid, signal.SIGINT)
        deadline = time.monotonic() + grace
        while any(proc.poll() is None for proc, _ in waiting) and time.monotonic() < deadline:
            time.sleep(0.05)
    for proc, tree in waiting:
        if proc.poll() is None:
            with contextlib.suppress(OSError, RuntimeError, subprocess.TimeoutExpired):
                _kill_tree(proc, tree)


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
        # A process this one may not read is not one it started. On macOS psutil can report that as
        # a `SystemError` rather than `AccessDenied`.
        with contextlib.suppress(psutil.Error, SystemError):
            if process.environ().get(name) == marker and process.status() != psutil.STATUS_ZOMBIE:
                found.add(process)
    return found


def running(pid):
    """Whether `pid` is a running process. `psutil.pid_exists` is not: it also counts a POSIX zombie
    and, on Windows, a terminated process whose object an open handle keeps (see `_live`)."""
    return _live(pid) is not None


def still_running(processes, timeout=None):
    """Wait up to `timeout` (default: the settle window) seconds for `processes` to exit; return those still running."""
    deadline = time.monotonic() + (SETTLE_SECONDS if timeout is None else timeout)
    while True:
        running = [process for process in processes if process.running()]
        if not running or time.monotonic() >= deadline:
            return running
        time.sleep(0.02)


class UnsettledGroup(RuntimeError):
    """A successful leader's tree was not shown to be empty; `result` keeps its receipt."""

    def __init__(self, result, message):
        super().__init__(message)
        self.result = result


class LeakedProcesses(UnsettledGroup):
    """A successful leader left members of its tree running; they were killed."""

    def __init__(self, result, kind, survivors):
        super().__init__(
            result,
            f"{len(survivors)} {kind} process(es) outlived the successful leader and were killed: "
            + ", ".join(survivors),
        )
        self.survivors = survivors


def _described(pids):
    """Running processes among `pids`, as `PID name` strings with the parent and the command line, or
    why it was unreadable: a survivor's name alone rarely says which of a tool's processes it is."""
    members = []
    for pid in pids:
        with contextlib.suppress(psutil.Error):
            if (process := _live(pid)) is not None:
                members.append(f"{pid} {process.name() or '?'} ({_details(process)})")
    return members


def _details(process):
    details = []
    for label, read in (("parent", process.ppid), ("command", lambda: shlex.join(process.cmdline()))):
        try:
            details.append(f"{label} {read()}")
        except psutil.Error as error:
            details.append(f"{label} unreadable: {type(error).__name__}")
    return "; ".join(details)


class _Group:
    """The POSIX process group the child leads. Its ID is the leader's PID, which stays reserved
    while the leader is unreaped or any member lives, so signalling it cannot reach an unrelated
    process."""

    kind = "same-group"

    def __init__(self, proc):
        self.pgid = proc.pid

    def members(self):
        pids = []
        for process in psutil.process_iter(["pid", "status"]):
            with contextlib.suppress(OSError, psutil.Error):
                if process.info["status"] != psutil.STATUS_ZOMBIE and os.getpgid(process.info["pid"]) == self.pgid:
                    pids.append(process.info["pid"])
        return _described(pids)

    def kill(self):
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(self.pgid, signal.SIGKILL)

    def close(self):
        pass


if os.name == "nt":
    _kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    _kernel32.CreateJobObjectW.argtypes = (wintypes.LPVOID, wintypes.LPCWSTR)
    _kernel32.CreateJobObjectW.restype = wintypes.HANDLE
    _kernel32.SetInformationJobObject.argtypes = (wintypes.HANDLE, ctypes.c_int, wintypes.LPVOID, wintypes.DWORD)
    _kernel32.SetInformationJobObject.restype = wintypes.BOOL
    _kernel32.QueryInformationJobObject.argtypes = (
        wintypes.HANDLE,
        ctypes.c_int,
        wintypes.LPVOID,
        wintypes.DWORD,
        wintypes.LPDWORD,
    )
    _kernel32.QueryInformationJobObject.restype = wintypes.BOOL
    _kernel32.AssignProcessToJobObject.argtypes = (wintypes.HANDLE, wintypes.HANDLE)
    _kernel32.AssignProcessToJobObject.restype = wintypes.BOOL
    _kernel32.TerminateJobObject.argtypes = (wintypes.HANDLE, wintypes.UINT)
    _kernel32.TerminateJobObject.restype = wintypes.BOOL
    _kernel32.CloseHandle.argtypes = (wintypes.HANDLE,)
    _kernel32.CloseHandle.restype = wintypes.BOOL
    _kernel32.OpenProcess.argtypes = (wintypes.DWORD, wintypes.BOOL, wintypes.DWORD)
    _kernel32.OpenProcess.restype = wintypes.HANDLE
    _kernel32.WaitForSingleObject.argtypes = (wintypes.HANDLE, wintypes.DWORD)
    _kernel32.WaitForSingleObject.restype = wintypes.DWORD

    class _BasicLimits(ctypes.Structure):
        _fields_ = (
            ("PerProcessUserTimeLimit", ctypes.c_int64),
            ("PerJobUserTimeLimit", ctypes.c_int64),
            ("LimitFlags", wintypes.DWORD),
            ("MinimumWorkingSetSize", ctypes.c_size_t),
            ("MaximumWorkingSetSize", ctypes.c_size_t),
            ("ActiveProcessLimit", wintypes.DWORD),
            ("Affinity", ctypes.c_size_t),
            ("PriorityClass", wintypes.DWORD),
            ("SchedulingClass", wintypes.DWORD),
        )

    class _ExtendedLimits(ctypes.Structure):
        _fields_ = (
            ("BasicLimitInformation", _BasicLimits),
            ("IoInfo", ctypes.c_uint64 * 6),
            ("ProcessMemoryLimit", ctypes.c_size_t),
            ("JobMemoryLimit", ctypes.c_size_t),
            ("PeakProcessMemoryUsed", ctypes.c_size_t),
            ("PeakJobMemoryUsed", ctypes.c_size_t),
        )


def _checked(succeeded):
    if not succeeded:
        raise ctypes.WinError(ctypes.get_last_error())
    return succeeded


_SYNCHRONIZE = 0x00100000
_PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
_WAIT_OBJECT_0 = 0


def _open_process(pid):
    """A handle to Windows process `pid`, or None if it cannot be opened (then psutil decides)."""
    return _kernel32.OpenProcess(_SYNCHRONIZE | _PROCESS_QUERY_LIMITED_INFORMATION, False, pid) or None


class _Job:
    """The Windows Job Object that holds the child and every descendant, from before the child's
    first instruction. Closing it kills what it still holds, so a test process that dies takes its
    trees with it."""

    kind = "same-job"
    _CREATE_SUSPENDED = 0x00000004
    _KILL_ON_JOB_CLOSE = 0x00002000
    _BASIC_PROCESS_ID_LIST = 3
    _EXTENDED_LIMIT_INFORMATION = 9
    _ERROR_MORE_DATA = 234

    def __init__(self, proc):
        """Hold the suspended `proc`, then resume it; kill it if it cannot be held."""
        self.handle = None
        try:
            self.handle = _checked(_kernel32.CreateJobObjectW(None, None))
            limits = _ExtendedLimits()
            limits.BasicLimitInformation.LimitFlags = self._KILL_ON_JOB_CLOSE
            _checked(
                _kernel32.SetInformationJobObject(
                    self.handle, self._EXTENDED_LIMIT_INFORMATION, ctypes.byref(limits), ctypes.sizeof(limits)
                )
            )
            # Popen keeps the process handle, which also keeps the PID from being reused.
            _checked(_kernel32.AssignProcessToJobObject(self.handle, int(proc._handle)))
            psutil.Process(proc.pid).resume()
        except BaseException:
            with contextlib.suppress(OSError, subprocess.TimeoutExpired):
                proc.kill()
                proc.wait(timeout=5)
            self.close()
            raise

    def members(self):
        return _described(self._pids())

    def _pids(self):
        capacity = 64
        while True:

            class _ProcessIds(ctypes.Structure):
                _fields_ = (
                    ("NumberOfAssignedProcesses", wintypes.DWORD),
                    ("NumberOfProcessIdsInList", wintypes.DWORD),
                    ("ProcessIdList", ctypes.c_size_t * capacity),
                )

            listing = _ProcessIds()
            listed = _kernel32.QueryInformationJobObject(
                self.handle, self._BASIC_PROCESS_ID_LIST, ctypes.byref(listing), ctypes.sizeof(listing), None
            )
            if listed and listing.NumberOfProcessIdsInList == listing.NumberOfAssignedProcesses:
                return listing.ProcessIdList[: listing.NumberOfProcessIdsInList]
            if not listed and ctypes.get_last_error() != self._ERROR_MORE_DATA:
                raise ctypes.WinError(ctypes.get_last_error())
            capacity = max(capacity, listing.NumberOfAssignedProcesses) * 2

    def kill(self):
        """Terminate every member, then wait until each one listed beforehand has ended: termination is
        asynchronous, and only a process's own handle says when it is over."""
        handles = [(pid, handle) for pid in self._pids() if (handle := _open_process(pid)) is not None]
        try:
            _checked(_kernel32.TerminateJobObject(self.handle, 1))
            end = time.monotonic() + _KILL_SECONDS
            for pid, handle in handles:
                remaining = max(0, round((end - time.monotonic()) * 1000))
                if _kernel32.WaitForSingleObject(handle, remaining) != _WAIT_OBJECT_0:
                    raise RuntimeError(f"{self.kind} process {pid} survived being killed")
        finally:
            for _, handle in handles:
                _kernel32.CloseHandle(handle)

    def close(self):
        if self.handle:
            _kernel32.CloseHandle(self.handle)
            self.handle = None


def _own(proc):
    """The tree of `proc`, started with `_popen_options`."""
    return _Job(proc) if os.name == "nt" else _Group(proc)


def _await_tree_exit(tree):
    end = time.monotonic() + _KILL_SECONDS
    while remaining := tree.members():
        if time.monotonic() >= end:
            raise RuntimeError(f"{tree.kind} processes survived being killed: {', '.join(remaining)}")
        time.sleep(0.02)


def _settle(tree):
    """Kill members of `tree` that outlived its leader; return the survivors found."""
    survivors = tree.members()
    if survivors:
        tree.kill()
        _await_tree_exit(tree)
    return survivors


def _kill_tree(proc, tree):
    """Kill `proc` and its tree, then reap `proc`."""
    tree.kill()
    proc.wait(timeout=5)
    _await_tree_exit(tree)


def _reset_signals():
    for name in _SIGNALS:
        signal.signal(getattr(signal, name), signal.SIG_DFL)


def _popen_options(reset_signals):
    if os.name == "nt":
        # Suspended until `_own` has its job hold it.
        return {"creationflags": _Job._CREATE_SUSPENDED}
    options = {"start_new_session": True}
    if reset_signals:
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
    tree is killed and the exception carries the tails as `output` and `stderr`. No member of the
    tree may outlive the leader: survivors are killed, and if the leader succeeded,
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
        tree = _own(proc)
        try:
            return _complete(proc, tree, command, out, err, timeout, observe)
        finally:
            tree.close()


def _complete(proc, tree, command, out, err, timeout, observe):
    _active[proc] = tree
    try:
        proc.wait(timeout=timeout)
    except BaseException as failure:
        note = ""
        try:
            _kill_tree(proc, tree)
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
        _active.pop(proc, None)
    note, survivors, settle_error = "", [], None
    try:
        survivors = _settle(tree)
    except (OSError, RuntimeError) as cleanup:
        settle_error = cleanup
        note = f"\nprocess cleanup failed: {cleanup}\n"
    _observe(observe, out, err)
    if survivors and proc.returncode != 0:
        note += f"\nkilled surviving {tree.kind} process(es): {', '.join(survivors)}\n"
    result = subprocess.CompletedProcess(command, proc.returncode, _tail(out), _tail(err) + note)
    if survivors and proc.returncode == 0:
        raise LeakedProcesses(result, tree.kind, survivors)
    if settle_error is not None and proc.returncode == 0:
        raise UnsettledGroup(result, f"could not settle the leader's {tree.kind} processes: {settle_error}")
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

    Takes `subprocess.Popen`'s arguments plus `reset_signals`; the child's tree is owned as `run`
    owns it. Use it as a context manager, or call `close`.
    """

    def __init__(self, command, *, reset_signals=False, **options):
        command = [os.fspath(arg) for arg in command]
        super().__init__(command, **_popen_options(reset_signals), **options)
        started.append(self.pid)
        self.tree = _own(self)

    def close(self):
        """Kill whatever of the tree still runs, reap the child and close its pipes."""
        try:
            _kill_tree(self, self.tree)
        finally:
            self.tree.close()
            for stream in (self.stdin, self.stdout, self.stderr):
                if stream is not None:
                    with contextlib.suppress(OSError):
                        stream.close()

    def __exit__(self, *exc):
        self.close()
        return False
