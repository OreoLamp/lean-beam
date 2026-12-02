# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Sequential line-delimited JSON-RPC requests to an owned subprocess."""

import json
import time

from .json_wire import decode_frame, same_json_scalar
from .pipe_lines import PipeLineReader


class LineRpcError(RuntimeError):
    """The server did not deliver a valid reply for the awaited request."""


class LineRpcClient:
    """Send one request at a time and wait for the reply with the same id.

    Notifications and replies to other ids are skipped. They do not extend the request deadline,
    which covers the whole wait. The caller owns the process and its streams.
    """

    def __init__(self, stdin, stdout, timeout_seconds):
        self.stdin = stdin
        self.lines = PipeLineReader(stdout)
        self.timeout_seconds = timeout_seconds

    def notify(self, payload):
        self.stdin.write(json.dumps(payload, separators=(",", ":")) + "\n")
        self.stdin.flush()

    def request(self, payload):
        expected_id = payload.get("id")
        self.notify(payload)
        deadline = time.monotonic() + self.timeout_seconds
        while True:
            try:
                line = self.lines.read_line(deadline=deadline)
            except TimeoutError:
                raise LineRpcError(
                    f"timed out after {self.timeout_seconds}s waiting for MCP response "
                    f"id={expected_id} method={payload.get('method')}"
                ) from None
            if not line:
                raise LineRpcError(f"missing MCP response for {payload}")
            try:
                message = decode_frame(line)
            except ValueError as error:
                raise LineRpcError(f"invalid JSON from server: {line!r}") from error
            if (
                isinstance(message, dict) and "id" in message
                and same_json_scalar(message["id"], expected_id)
            ):
                return message
