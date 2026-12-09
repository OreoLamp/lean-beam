# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Single-consumer pipe framing for test clients; the caller owns the stream lifetime."""

import os
import select
import time

if os.name == "nt":
    import ctypes
    import msvcrt
    from ctypes import wintypes

    _ERROR_BROKEN_PIPE = 109
    _kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    _peek_named_pipe = _kernel32.PeekNamedPipe
    _peek_named_pipe.argtypes = (
        wintypes.HANDLE,
        wintypes.LPVOID,
        wintypes.DWORD,
        wintypes.LPDWORD,
        wintypes.LPDWORD,
        wintypes.LPDWORD,
    )
    _peek_named_pipe.restype = wintypes.BOOL

    def _readable(stream, timeout):
        """Poll the pipe: Windows `select` accepts only sockets."""
        handle = msvcrt.get_osfhandle(stream.fileno())
        available = wintypes.DWORD()
        deadline = time.monotonic() + timeout
        while _peek_named_pipe(handle, None, 0, None, ctypes.byref(available), None):
            if available.value:
                return True
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.01)
        error = ctypes.get_last_error()
        if error == _ERROR_BROKEN_PIPE:
            # A closed writer fails the peek; the read then reports EOF.
            return True
        raise ctypes.WinError(error)

else:

    def _readable(stream, timeout):
        ready, _, _ = select.select([stream], [], [], timeout)
        return bool(ready)


class PipeLineReader:
    """Keep read-ahead across manual and continuous reads of the same subprocess stdout.

    A dedicated reader may block on every platform. Deadline reads wait for pipe readiness:
    `select` on POSIX, `PeekNamedPipe` polling on Windows (not yet run there).
    Never read the supplied stream through another buffered wrapper or consumer concurrently.
    Returned bytes include the newline, or an unterminated final line at EOF; empty bytes mean EOF.
    A record exceeding `max_bytes` raises ValueError, including before a newline arrives.
    """

    def __init__(self, stream, *, max_bytes=None):
        self.stream = stream
        self._pending = bytearray()
        self._scanned = 0
        self._eof = False
        self.max_bytes = max_bytes

    def read_line(self, *, deadline=None):
        while True:
            # A complete buffered line is returned even after the deadline; only waiting is bounded.
            newline = self._pending.find(b"\n", self._scanned)
            size = len(self._pending) if newline == -1 else newline + 1
            if self.max_bytes is not None and size > self.max_bytes:
                raise ValueError(f"pipe line exceeds {self.max_bytes} bytes")
            if newline >= 0:
                line = bytes(self._pending[:size])
                del self._pending[:size]
                self._scanned = 0
                return line
            if self._eof:
                line = bytes(self._pending)
                self._pending.clear()
                self._scanned = 0
                return line
            self._scanned = size
            remaining = None if deadline is None else deadline - time.monotonic()
            if remaining is not None and remaining <= 0:
                raise TimeoutError("pipe line deadline expired")
            if remaining is not None and not _readable(self.stream, remaining):
                continue
            chunk = os.read(self.stream.fileno(), 64 * 1024)
            if chunk:
                self._pending.extend(chunk)
            else:
                self._eof = True
