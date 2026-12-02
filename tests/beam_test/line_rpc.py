# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Sequential line-delimited JSON-RPC requests to an owned subprocess."""

import os
import select
import time

from .json_wire import decode_frame, encode_frame, same_json_scalar
from .pipe_lines import PipeLineReader


class LineRpcError(RuntimeError):
    """The server did not deliver a valid reply for the awaited request."""


class LineRpcClient:
    """Correlate sequential JSON lines over exclusive, caller-owned POSIX pipes.

    One deadline covers writing the frame and reading through messages for other IDs.
    A failed send can leave a partial frame. The caller must dispose of the exchange.
    """

    def __init__(self, stdin, stdout, timeout_seconds):
        self.stdin = stdin
        os.set_blocking(stdin.fileno(), False)
        self.lines = PipeLineReader(stdout)
        self.timeout_seconds = timeout_seconds

    def _send(self, payload, deadline):
        remaining = memoryview(encode_frame(payload))
        while remaining:
            seconds = deadline - time.monotonic()
            if seconds <= 0 or not select.select([], [self.stdin], [], seconds)[1]:
                raise LineRpcError("timed out writing JSON-RPC request; delivery is unconfirmed")
            try:
                count = os.write(self.stdin.fileno(), remaining)
            except BlockingIOError:
                continue
            except OSError as error:
                raise LineRpcError(f"writing JSON-RPC request failed; delivery is unconfirmed: {error}") from error
            remaining = remaining[count:]

    def request(self, payload):
        expected_id = payload.get("id")
        deadline = time.monotonic() + self.timeout_seconds
        self._send(payload, deadline)
        while True:
            try:
                line = self.lines.read_line(deadline=deadline)
            except TimeoutError:
                raise LineRpcError(
                    f"timed out after {self.timeout_seconds}s waiting for JSON-RPC response "
                    f"id={expected_id} method={payload.get('method')}"
                ) from None
            if not line:
                raise LineRpcError(f"missing JSON-RPC response for {payload}")
            try:
                message = decode_frame(line)
            except ValueError as error:
                raise LineRpcError(f"invalid JSON from server: {line!r}") from error
            if (
                isinstance(message, dict) and "id" in message
                and same_json_scalar(message["id"], expected_id)
            ):
                return message
