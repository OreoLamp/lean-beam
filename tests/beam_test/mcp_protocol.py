# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""MCP revisions and validation of frames at the test transport boundary."""

import re

from .json_wire import decode_frame

MCP_LEGACY_PROTOCOL_VERSION = "2025-11-25"
MCP_MODERN_PROTOCOL_VERSION = "2026-07-28"
MCP_PUBLIC_CACHE_TTL_MS = 60 * 60 * 1000
MCP_TRACE_HEADER = re.compile(r"lean-beam-mcp trace [0-9]+:")
OMITTED = object()


def canonical_request_id(request_id):
    if type(request_id) not in (str, int):
        raise RuntimeError(f"MCP request id must be a string or integer, got {request_id!r}")
    return request_id


def decode_mcp_frame(line):
    try:
        return decode_frame(line)
    except ValueError as error:
        raise RuntimeError(f"stdout line is not valid JSON: {error}: {line!r}") from error


def decode_tracked_message(line):
    message = decode_mcp_frame(line)
    if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
        raise RuntimeError(f"expected a JSON-RPC 2.0 object: {message}")
    if "method" in message:
        if not isinstance(message["method"], str):
            raise RuntimeError(f"MCP method must be a string: {message}")
        if "id" not in message and ("result" in message or "error" in message):
            raise RuntimeError(f"MCP notification contains a response field: {message}")
    else:
        if ("result" in message) == ("error" in message):
            raise RuntimeError(f"MCP response must contain exactly one of result and error: {message}")
        canonical_request_id(message.get("id"))
    return message
