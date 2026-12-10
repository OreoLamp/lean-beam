# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""MCP application boundary: startup without runtime admission, raw stdio framing and reply ID spelling.

The server runs straight from the checkout build product. A checkout has no installation record,
so it cannot be admitted at all, which is the strongest form of "discovery needs no runtime".
Request dispatch, protocol negotiation and lifetimes are owned by the Lean `mcp.*` cases; the
installed layout and launcher identity are owned by the integration tier.
"""

import subprocess

import pytest
from beam_test import processes
from beam_test.env import apply_overrides
from beam_test.json_wire import decode_json, same_json_scalar
from beam_test.mcp_protocol import MCP_MODERN_PROTOCOL_VERSION
from beam_test.mcp_scenarios import (
    expect_error_code,
    expect_null_id_error,
    expect_result,
    launch_mcp_client,
    require_modern_result_envelope,
    with_modern_metadata,
)

DISCOVER = (
    b'{"jsonrpc":"2.0","id":"%s","method":"server/discover","params":{"_meta":{'
    b'"io.modelcontextprotocol/protocolVersion":"%s","io.modelcontextprotocol/clientCapabilities":{}}}}'
)
INITIALIZE_NULL_PARAMS = b'{"jsonrpc":"2.0","id":%s,"method":"initialize","params":null}'
VERSION = MCP_MODERN_PROTOCOL_VERSION.encode("ascii")


@pytest.fixture
def mcp_binary(products):
    return products("lean-beam-mcp")


@pytest.fixture
def unadmitted_home(tmp_path):
    """An installation root that does not exist: resolving any runtime would fail or create it."""
    return tmp_path / "missing"


def discover(request_id):
    return DISCOVER % (request_id.encode("ascii"), VERSION)


def serve_frames(mcp_binary, execution_env, unadmitted_home, tmp_path, stdin):
    """Feed raw bytes, close stdin, and return the exact reply frames after a clean exit."""
    env = apply_overrides(dict(execution_env), {"BEAM_HOME": unadmitted_home})
    # Exact bytes: framing is the contract.
    pipes = {"stdin": subprocess.PIPE, "stdout": subprocess.PIPE, "stderr": subprocess.PIPE}
    with processes.Owned([mcp_binary], env=env, cwd=tmp_path, **pipes) as server:
        stdout, stderr = server.communicate(stdin, timeout=15)
    assert server.returncode == 0 and not stderr, (server.returncode, stderr)
    assert not unadmitted_home.exists(), "serving created runtime state"
    assert stdout.endswith(b"\n"), stdout
    return stdout.removesuffix(b"\n").split(b"\n")


def test_discovery_replies_without_resolving_a_runtime(mcp_binary, execution_env, unadmitted_home, tmp_path):
    with launch_mcp_client(
        [mcp_binary],
        cwd=tmp_path,
        timeout=15,
        extra_env={"BEAM_HOME": unadmitted_home},
        label="discovery without runtime admission",
    ) as client:
        request = client.send_request("server/discover", with_modern_metadata())
        client.close_input()
        result = expect_result(client.read_response(request))
        versions = result.get("supportedVersions") if isinstance(result, dict) else None
        assert isinstance(versions, list) and all(isinstance(version, str) for version in versions), result
        assert MCP_MODERN_PROTOCOL_VERSION in versions, result
        client.finish()
        assert not client.notifications, f"discovery emitted extra messages: {client.notifications}"
    assert not unadmitted_home.exists(), "discovery created runtime state"


# Each row runs in its own process. Rows that fail are followed by a valid request, so a reply
# for the next frame shows that the reader recovered; closing stdin and draining stdout to EOF
# exposes a missing or extra reply.
FRAMING_SUCCESS = [
    pytest.param(discover("lf") + b"\n", "lf", id="LF-terminated"),
    pytest.param(discover("crlf") + b"\r\n", "crlf", id="CRLF-terminated"),
]
FRAMING_REJECTED = [
    pytest.param(
        b'{"jsonrpc":"1.0","id":"invalid-envelope","method":"server/discover"}\n',
        "invalid-envelope",
        -32600,
        'jsonrpc="2.0"',
        id="invalid-envelope-with-usable-id",
    ),
    pytest.param(
        b'{"jsonrpc":"2.0","id":"duplicate","method":"server/discover","params":{},"params":{}}\n',
        None,
        -32700,
        "duplicate object key",
        id="duplicate-member",
    ),
    pytest.param(b"\n", None, -32700, "unexpected end of input", id="blank-line"),
    pytest.param(
        b'{"jsonrpc":"2.0","id":1.5,"method":"server/discover"}\n',
        None,
        -32600,
        "request id must be a string or integer",
        id="fractional-request-id",
    ),
]


@pytest.mark.parametrize(("stdin", "expected_id"), FRAMING_SUCCESS)
def test_terminated_frame_gets_exactly_one_reply(
    mcp_binary, execution_env, unadmitted_home, tmp_path, stdin, expected_id
):
    (frame,) = serve_frames(mcp_binary, execution_env, unadmitted_home, tmp_path, stdin)
    response = decode_json(frame)
    assert response.get("jsonrpc") == "2.0" and same_json_scalar(response.get("id"), expected_id), response
    result = expect_result(response)
    require_modern_result_envelope(result, expected_id)
    assert MCP_MODERN_PROTOCOL_VERSION in result.get("supportedVersions", []), response


@pytest.mark.parametrize(("stdin", "expected_id", "code", "message_part"), FRAMING_REJECTED)
def test_rejected_frame_gets_one_error_and_the_reader_recovers(
    mcp_binary, execution_env, unadmitted_home, tmp_path, stdin, expected_id, code, message_part
):
    rejected, recovered = serve_frames(
        mcp_binary, execution_env, unadmitted_home, tmp_path, stdin + discover("after") + b"\n"
    )
    response = decode_json(rejected)
    if expected_id is None:
        error = expect_null_id_error(response, code)
    else:
        assert response.get("jsonrpc") == "2.0" and same_json_scalar(response.get("id"), expected_id), response
        error = expect_error_code(response, code)
    assert message_part in error["message"], response
    follow_up = decode_json(recovered)
    assert same_json_scalar(follow_up.get("id"), "after"), follow_up
    assert MCP_MODERN_PROTOCOL_VERSION in expect_result(follow_up).get("supportedVersions", []), follow_up


def test_final_frame_without_a_terminator_is_processed_at_eof(mcp_binary, execution_env, unadmitted_home, tmp_path):
    (frame,) = serve_frames(
        mcp_binary, execution_env, unadmitted_home, tmp_path, INITIALIZE_NULL_PARAMS % b'"eof-tail"'
    )
    response = decode_json(frame)
    assert response.get("jsonrpc") == "2.0" and same_json_scalar(response.get("id"), "eof-tail"), response
    error = expect_error_code(response, -32602)
    assert "initialize params must be an object, got null" in error["message"], response


@pytest.mark.parametrize("spelling", [b"1.0", b"1e0"])
def test_equivalent_numeric_request_ids_are_answered_as_the_integer(
    mcp_binary, execution_env, unadmitted_home, tmp_path, spelling
):
    # `1`, `1.0` and `1e0` are distinct wire values: the strict decoder reports an int only for
    # the integer token, so a float, string or bool reply ID would fail the exact-type comparison.
    (frame,) = serve_frames(
        mcp_binary, execution_env, unadmitted_home, tmp_path, INITIALIZE_NULL_PARAMS % spelling + b"\n"
    )
    response = decode_json(frame)
    assert response.get("jsonrpc") == "2.0", response
    assert expect_error_code(response, -32602)["message"] == "initialize params must be an object, got null", response
    assert same_json_scalar(response.get("id"), 1), response
