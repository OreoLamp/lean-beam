# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""MCP application boundary: the shipped binary's real stdin, read without a runtime.

The server runs straight from the checkout build product, which has no installation record and so
cannot admit any runtime: its replies show that discovery and argument rejection need none. Line
framing itself (endings, rejected frames, recovery, request ID spelling) is owned in process by
`mcp.framing.*`, which reads lines through `IO.FS.Stream.ofBuffer`. Only these two cases exercise the
line reader production uses, the real stdin handle's, on what it alone could get wrong: a CRLF line
ending and a final frame that EOF ends without a terminator.
"""

import subprocess

from beam_test import processes
from beam_test.json_wire import decode_json
from beam_test.mcp import MODERN_PROTOCOL_VERSION as VERSION


def serve_frames(mcp_binary, execution_env, tmp_path, stdin):
    """Feed raw bytes, close stdin, and return the exact reply frames after a clean exit."""
    pipes = {"stdin": subprocess.PIPE, "stdout": subprocess.PIPE, "stderr": subprocess.PIPE}
    with processes.Owned([mcp_binary], env=dict(execution_env), cwd=tmp_path, **pipes) as server:
        stdout, stderr = server.communicate(stdin, timeout=15)
    assert server.returncode == 0 and not stderr, (server.returncode, stderr)
    assert stdout.endswith(b"\n"), stdout
    return [decode_json(frame) for frame in stdout.removesuffix(b"\n").split(b"\n")]


def test_crlf_frame_is_discovered_without_a_runtime(products, execution_env, tmp_path):
    frame = (
        b'{"jsonrpc":"2.0","id":"crlf","method":"server/discover","params":{"_meta":{'
        b'"io.modelcontextprotocol/protocolVersion":"%s","io.modelcontextprotocol/clientCapabilities":{}}}}\r\n'
    ) % VERSION.encode()
    (reply,) = serve_frames(products("lean-beam-mcp"), execution_env, tmp_path, frame)
    assert reply.get("id") == "crlf", reply
    assert VERSION in reply["result"]["supportedVersions"], reply


def test_final_frame_without_a_terminator_is_processed_at_eof(products, execution_env, tmp_path):
    frame = b'{"jsonrpc":"2.0","id":"eof-tail","method":"initialize","params":null}'
    (reply,) = serve_frames(products("lean-beam-mcp"), execution_env, tmp_path, frame)
    assert reply.get("id") == "eof-tail", reply
    assert reply["error"]["code"] == -32602, reply
    assert reply["error"]["message"] == "initialize params must be an object, got null", reply
