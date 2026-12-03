# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Test the strict wire decoder and MCP scenario oracles against literal cases."""

import os

import pytest
from beam_test.json_wire import decode_frame, decode_json
from beam_test.mcp_protocol import decode_tracked_message
from beam_test.mcp_scenarios import expect_error_code, expect_null_id_error, require_progress_sequence
from beam_test.mcp_text import extract_tool_text

pytestmark = pytest.mark.unit


@pytest.mark.parametrize(
    ("data", "problem"),
    [
        (b'{"result":{"key":0,"key":1}}', "duplicate JSON member 'key'"),
        (b'{"result":NaN}', "non-JSON constant NaN"),
        (b'{"result":Infinity}', "non-JSON constant Infinity"),
        (b'{"result":-Infinity}', "non-JSON constant -Infinity"),
        (b'{"result":1e309}', "non-finite JSON number"),
        (b'{"result":-1e309}', "non-finite JSON number"),
    ],
)
def test_strict_json_rejects_ambiguous_values(data, problem):
    with pytest.raises(ValueError, match=problem):
        decode_json(data)


@pytest.mark.parametrize("data", [b"{}\n\n", b"{\n}\n"])
def test_json_frame_requires_exactly_one_line(data):
    with pytest.raises(ValueError, match="multiple lines in JSON frame"):
        decode_frame(data)


@pytest.mark.parametrize(
    ("frame", "problem"),
    [
        (b"[]\n", "expected a JSON-RPC 2.0 object"),
        (
            b'{"jsonrpc":"2.0","id":1,"result":null,"error":{"code":-1,"message":"failure"}}\n',
            "exactly one of result and error",
        ),
        (b'{"jsonrpc":"2.0","id":1}\n', "exactly one of result and error"),
        (b'{"jsonrpc":"2.0","method":1}\n', "MCP method must be a string"),
        (b'{"jsonrpc":"2.0","id":true,"result":"reply"}\n', "id must be a string or integer"),
        (b'{"jsonrpc":"2.0","id":1.0,"result":"reply"}\n', "id must be a string or integer"),
        (b'{"jsonrpc":"2.0","id":1e0,"result":"reply"}\n', "id must be a string or integer"),
    ],
)
def test_tracked_decoder_rejects_malformed_messages(frame, problem):
    with pytest.raises(RuntimeError, match=problem):
        decode_tracked_message(frame)


@pytest.mark.parametrize("code", [True, 1.0])
def test_error_code_requires_an_integer_even_when_equal_in_python(code):
    response = {"jsonrpc": "2.0", "id": 1, "error": {"code": code, "message": "failure"}}
    with pytest.raises(RuntimeError, match="integer code"):
        expect_error_code(response, 1)


@pytest.mark.skipif(os.name != "posix", reason="manual deadline reads use POSIX pipe readiness")
@pytest.mark.parametrize(
    ("frame", "problem"),
    [
        (b'{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"parse error"}}\n', None),
        (b'{"jsonrpc":"2.0","error":{"code":-32700,"message":"parse error"}}\n', "explicit null id"),
    ],
)
def test_raw_error_requires_explicit_null_id(mcp_child, frame, problem):
    with mcp_child(f"os.write(1, {frame!r}); sys.stdin.read()", drain_stdout=False) as client:
        response = client.read_raw_message("parse error fixture")
        if problem:
            with pytest.raises(RuntimeError, match=problem):
                expect_null_id_error(response, -32700)
        else:
            assert expect_null_id_error(response, -32700)["message"] == "parse error"
        client.finish()


@pytest.mark.parametrize(
    ("params", "problem"),
    [
        ({"progressToken": True, "progress": 1}, "invalid progress token"),
        ({"progressToken": 1.0, "progress": 1}, "wrong progress token"),
        ({"progressToken": 1, "progress": True}, "progress is not numeric"),
    ],
)
def test_progress_comparison_keeps_scalar_types(params, problem):
    notifications = [{"jsonrpc": "2.0", "method": "notifications/progress", "params": params}]
    with pytest.raises(RuntimeError, match=problem):
        require_progress_sequence(notifications, 1, "fixture")


@pytest.mark.parametrize("fields", [{}, {"isError": 0}, {"isError": None}, {"isError": True}])
def test_successful_tool_requires_explicit_false(fields):
    result = {"content": [{"type": "text", "text": "dropped: true"}], **fields}
    with pytest.raises(AssertionError, match="expected isError=False"):
        extract_tool_text(result)
