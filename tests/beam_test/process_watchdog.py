# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Test-side process watchdog; no dependency of the installed Beam commands."""

from __future__ import annotations

import argparse
import contextlib
import ctypes
import io
import math
import os
import signal
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable
from pathlib import Path
from typing import TextIO

from .json_wire import decode_json
from .test_env import validate_scratch_base


def process_is_running(pid):
    """Observe a fresh fixture PID without treating an unreaped zombie as running."""
    if os.name == "nt":
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel.OpenProcess.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_uint32]
        kernel.OpenProcess.restype = ctypes.c_void_p
        kernel.WaitForSingleObject.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
        kernel.WaitForSingleObject.restype = ctypes.c_uint32
        kernel.CloseHandle.argtypes = [ctypes.c_void_p]
        handle = kernel.OpenProcess(0x00100000, False, pid)  # SYNCHRONIZE
        if not handle:
            assert ctypes.get_last_error() == 87, ctypes.get_last_error()  # no such process
            return False
        try:
            status = kernel.WaitForSingleObject(handle, 0)
            assert status in [0, 258], (status, ctypes.get_last_error())
            return status == 258  # WAIT_TIMEOUT
        finally:
            kernel.CloseHandle(handle)
    result = subprocess.run(
        ["ps", "-p", str(pid), "-o", "stat="], capture_output=True, text=True, timeout=5, check=False
    )
    if result.returncode not in (0, 1):
        raise RuntimeError(f"ps failed: {result.stderr}")
    state = result.stdout.strip()
    return bool(state) and not state.startswith("Z")


class UnsettledGroup(RuntimeError):
    """A successful leader's process group was not shown to be empty; `result` keeps its receipt."""

    def __init__(self, result, message):
        super().__init__(message)
        self.result = result


class LeakedProcesses(UnsettledGroup):
    """A successful leader left same-group processes running; the watchdog killed them."""

    def __init__(self, result, survivors):
        super().__init__(
            result,
            f"{len(survivors)} same-group process(es) outlived the successful leader and were killed: "
            + ", ".join(survivors),
        )
        self.survivors = survivors


def _live_group_members(pgid):
    """List non-zombie processes in a POSIX process group as `PID command` strings."""
    result = subprocess.run(
        ["ps", "-A", "-o", "pid=", "-o", "pgid=", "-o", "stat=", "-o", "comm="],
        capture_output=True,
        text=True,
        timeout=5,
        check=False,
    )
    if result.returncode != 0:
        raise RuntimeError(f"ps failed: {result.stderr.strip()}")
    members = []
    for line in result.stdout.splitlines():
        fields = line.split(None, 3)
        if len(fields) >= 3 and int(fields[1]) == pgid and not fields[2].startswith("Z"):
            members.append(f"{fields[0]} {fields[3] if len(fields) == 4 else '?'}")
    return members


def _settle_group(proc, deadline=5.0):
    """Kill same-group processes that outlived the reaped leader and confirm they are gone.

    Return the survivors found. A live member keeps the leader's PID reserved as its group ID,
    so signalling the group cannot reach an unrelated process.
    """
    survivors = _live_group_members(proc.pid)
    if not survivors:
        return survivors
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        return survivors
    _await_group_exit(proc.pid, deadline)
    return survivors


def _await_group_exit(pgid, deadline=5.0):
    end = time.monotonic() + deadline
    while remaining := _live_group_members(pgid):
        if time.monotonic() >= end:
            raise RuntimeError(f"same-group processes survived SIGKILL: {', '.join(remaining)}")
        time.sleep(0.02)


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


def _terminate_tree(proc):
    if os.name == "posix":
        with contextlib.suppress(ProcessLookupError):
            os.killpg(proc.pid, signal.SIGKILL)
    else:
        # Scope cleanup to the process this watchdog started and its descendants.
        cleanup_error = None
        try:
            result = subprocess.run(
                ["taskkill", "/PID", str(proc.pid), "/T", "/F"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5,
                check=False,
            )
            if result.returncode != 0 and proc.poll() is None:
                cleanup_error = OSError(f"taskkill exited with code {result.returncode}")
        except (OSError, subprocess.TimeoutExpired) as error:
            cleanup_error = error
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)
        if cleanup_error is not None:
            raise cleanup_error
        return
    proc.wait(timeout=5)
    # Non-leader members keep the group ID reserved until they exit, so this cannot match a reuse.
    _await_group_exit(proc.pid)


def _scratch_directory(scratch):
    if scratch is not None:
        root = Path(scratch)
        if not root.is_absolute() or not root.is_dir():
            raise ValueError(f"watchdog scratch must be an existing absolute directory: {root}")
        return root

    owned_root = os.environ.get("BEAM_TEST_ENV_ROOT")
    if owned_root:
        root = Path(owned_root)
        try:
            root = validate_scratch_base(root)
        except ValueError as error:
            raise ValueError(f"invalid BEAM_TEST_ENV_ROOT for watchdog captures: {error}") from error
        temp = root / "tmp"
        if temp.is_symlink() or not temp.is_dir():
            raise ValueError(f"BEAM_TEST_ENV_ROOT must name an existing owned test environment: {root}")
        return temp

    requested = os.environ.get("BEAM_TEST_TMP_ROOT") or (tempfile.gettempdir() if os.name == "nt" else "/tmp")
    try:
        return validate_scratch_base(requested)
    except ValueError as error:
        raise ValueError(f"invalid watchdog scratch root: {error}") from error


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


def _snapshot_text_stream(stream):
    return io.TextIOWrapper(io.BufferedReader(_SnapshotReader(stream)), encoding="utf-8", errors="replace")


def _observe(observer, out, err):
    if observer is None:
        return
    with _snapshot_text_stream(out) as output, _snapshot_text_stream(err) as diagnostic:
        observer(output, diagnostic)


def run_with_watchdog(
    command,
    *,
    timeout: float | None,
    cwd=None,
    env=None,
    scratch=None,
    observe: Callable[[TextIO, TextIO], None] | None = None,
):
    """Return bounded output tails, preserve exit status, and raise TimeoutExpired on timeout.

    Output goes to regular files so descendants retaining stdout/stderr cannot block collection.
    Returned strings are bounded; the temporary files have no disk-usage limit.
    Timeout cleanup targets the owned POSIX process group or Windows process tree. Each
    cleanup wait is bounded separately; the timeout is not an OS process-creation bound.
    `timeout=None` waits without a deadline. An observer can inspect both complete, rewound text
    captures before bounded tails are returned. Tails and observer text replace invalid UTF-8 and
    normalize CR; an observer that needs the exact bytes reads `stream.buffer` instead.
    """
    if timeout is not None and (
        isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not math.isfinite(timeout) or timeout <= 0
    ):
        raise ValueError("watchdog timeout must be None or finite and positive")
    command = [os.fspath(arg) for arg in command]
    scratch_dir = _scratch_directory(scratch)
    with tempfile.TemporaryFile(dir=scratch_dir) as out, tempfile.TemporaryFile(dir=scratch_dir) as err:
        proc = subprocess.Popen(
            command,
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=out,
            stderr=err,
            start_new_session=(os.name == "posix"),
        )
        try:
            proc.wait(timeout=timeout)
        except BaseException as failure:
            cleanup_message = ""
            try:
                _terminate_tree(proc)
            except (OSError, RuntimeError, subprocess.TimeoutExpired) as cleanup:
                cleanup_message = f"\nwatchdog cleanup failed: {cleanup}\n"
            if isinstance(failure, subprocess.TimeoutExpired):
                try:
                    _observe(observe, out, err)
                except Exception as observation_error:
                    cleanup_message += f"\nwatchdog output observation failed: {observation_error}\n"
            # Interrupted callers report the same bounded evidence as timed-out ones.
            failure.output = _tail(out)
            failure.stderr = _tail(err) + cleanup_message
            raise
        cleanup_message = ""
        survivors = []
        settle_error = None
        if os.name == "posix":
            # The leader owns its group: no member may outlive it, whatever its exit status.
            try:
                survivors = _settle_group(proc)
            except (OSError, RuntimeError, subprocess.TimeoutExpired) as cleanup:
                settle_error = cleanup
                cleanup_message = f"\nwatchdog cleanup failed: {cleanup}\n"
        _observe(observe, out, err)
        if survivors and proc.returncode != 0:
            cleanup_message += f"\nwatchdog killed surviving same-group process(es): {', '.join(survivors)}\n"
        result = subprocess.CompletedProcess(command, proc.returncode, _tail(out), _tail(err) + cleanup_message)
        if survivors and proc.returncode == 0:
            raise LeakedProcesses(result, survivors)
        if settle_error is not None and proc.returncode == 0:
            raise UnsettledGroup(result, f"watchdog could not settle the leader's process group: {settle_error}")
        return result


class InvalidJsonOutput(ValueError):
    """A command's stdout was not exactly one strict JSON value; `result` keeps its receipt."""

    def __init__(self, result):
        super().__init__(f"invalid JSON stdout: {result!r}")
        self.result = result


def run_json_command(command, *, timeout, **options):
    """Run `command` under the watchdog and decode its complete stdout bytes as one strict JSON value.

    Returned tails are bounded and lossy, so decoding reads the observer's exact bytes. Raises
    `InvalidJsonOutput` carrying the receipt when stdout is not exactly one valid JSON value.
    """
    stdout = b""

    def observe(out, _err):
        nonlocal stdout
        stdout = out.buffer.read()

    result = run_with_watchdog(command, timeout=timeout, observe=observe, **options)
    try:
        return result, decode_json(stdout)
    except ValueError as error:
        raise InvalidJsonOutput(result) from error


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--timeout", type=float, required=True)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("a command is required after --")
    try:
        result = run_with_watchdog(command, timeout=args.timeout)
    except ValueError as error:
        parser.error(str(error))
    except subprocess.TimeoutExpired as error:
        sys.stdout.write(error.output or "")
        sys.stderr.write(error.stderr or "")
        sys.stderr.write(f"\nexternal watchdog expired after {args.timeout:g} seconds\n")
        return 124
    except UnsettledGroup as error:
        sys.stdout.write(error.result.stdout)
        sys.stderr.write(error.result.stderr)
        sys.stderr.write(f"\nexternal watchdog: {error}\n")
        return 1
    else:
        sys.stdout.write(result.stdout)
        sys.stderr.write(result.stderr)
        return result.returncode if result.returncode >= 0 else 128 - result.returncode


if __name__ == "__main__":
    sys.exit(main())
