# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check emitted wire objects against literal expectations."""

import json

import pytest
from beam_test.mcp_protocol import OMITTED
from beam_test.mcp_scenarios import call_tool, with_modern_metadata, workspace_arguments

pytestmark = pytest.mark.unit


LITERALS = [None, False, 0, "", [], [["path", "Main.lean"]]]


def test_request_and_notification_preserve_literal_params(mcp_child):
    with mcp_child("""
frames = [json.loads(line) for line in sys.stdin]
for frame in frames:
    if "id" in frame and frame["id"] != 9:
        print(json.dumps({"jsonrpc": "2.0", "id": frame["id"], "result": "received"}))
print(json.dumps({"jsonrpc": "2.0", "id": 9, "result": frames}), flush=True)
""") as client:
        client.notify("fixture/omitted")
        for value in LITERALS:
            client.notify("fixture/literal", value)
        client.notify("fixture/malformed-meta", {"_meta": [["progressToken", 0]]})
        requests = [client.send_request("fixture/literal", value) for value in LITERALS]
        client.send_request("fixture/omitted", request_id=9)
        client.close_input()
        for request_id in requests:
            client.read_response(request_id)
        actual = client.read_response(9)["result"]
        expected = [
            {"jsonrpc": "2.0", "method": "fixture/omitted"},
            {"jsonrpc": "2.0", "method": "fixture/literal", "params": None},
            {"jsonrpc": "2.0", "method": "fixture/literal", "params": False},
            {"jsonrpc": "2.0", "method": "fixture/literal", "params": 0},
            {"jsonrpc": "2.0", "method": "fixture/literal", "params": ""},
            {"jsonrpc": "2.0", "method": "fixture/literal", "params": []},
            {"jsonrpc": "2.0", "method": "fixture/literal", "params": [["path", "Main.lean"]]},
            {"jsonrpc": "2.0", "method": "fixture/malformed-meta", "params": {"_meta": [["progressToken", 0]]}},
            {"jsonrpc": "2.0", "id": 1, "method": "fixture/literal", "params": None},
            {"jsonrpc": "2.0", "id": 2, "method": "fixture/literal", "params": False},
            {"jsonrpc": "2.0", "id": 3, "method": "fixture/literal", "params": 0},
            {"jsonrpc": "2.0", "id": 4, "method": "fixture/literal", "params": ""},
            {"jsonrpc": "2.0", "id": 5, "method": "fixture/literal", "params": []},
            {"jsonrpc": "2.0", "id": 6, "method": "fixture/literal", "params": [["path", "Main.lean"]]},
            {"jsonrpc": "2.0", "id": 9, "method": "fixture/omitted"},
        ]
        assert json.dumps(actual, sort_keys=True) == json.dumps(expected, sort_keys=True)
        client.finish()


def test_tool_calls_preserve_literal_arguments(mcp_child):
    with mcp_child(r"""
for line in sys.stdin:
    frame = json.loads(line)
    result = {"isError": False, "content": [{"type": "text", "text": "[frame]\n" + line}]}
    print(json.dumps({"jsonrpc": "2.0", "id": frame["id"], "result": result}), flush=True)
""") as client:
        rows = [
            (OMITTED, {"name": "lean_sync"}),
            (None, {"name": "lean_sync", "arguments": None}),
            (False, {"name": "lean_sync", "arguments": False}),
            (0, {"name": "lean_sync", "arguments": 0}),
            ("", {"name": "lean_sync", "arguments": ""}),
            ([], {"name": "lean_sync", "arguments": []}),
            ([["path", "Main.lean"]], {"name": "lean_sync", "arguments": [["path", "Main.lean"]]}),
            ({"workspace": None}, {"name": "lean_sync", "arguments": {"workspace": None}}),
        ]
        for wire_id, (arguments, expected_params) in enumerate(rows, start=1):
            echoed = call_tool(client, "lean_sync", arguments).section("frame")
            expected = {"jsonrpc": "2.0", "id": wire_id, "method": "tools/call", "params": expected_params}
            assert json.dumps(json.loads(echoed), sort_keys=True) == json.dumps(expected, sort_keys=True)
        client.finish()


def test_direct_tool_request_preserves_malformed_workspace_and_metadata(mcp_child):
    with mcp_child("""
line = sys.stdin.readline()
print(json.dumps({"jsonrpc": "2.0", "id": 7, "result": json.loads(line)}), flush=True)
sys.stdin.read()
""") as client:
        response = client.request(
            "tools/call",
            {
                "name": "lean_sync",
                "arguments": {"workspace": [["root", "elsewhere"]]},
                "_meta": [["progressToken", False]],
            },
            request_id=7,
        )
        expected = {
            "jsonrpc": "2.0",
            "id": 7,
            "method": "tools/call",
            "params": {
                "name": "lean_sync",
                "arguments": {"workspace": [["root", "elsewhere"]]},
                "_meta": [["progressToken", False]],
            },
        }
        assert json.dumps(response["result"], sort_keys=True) == json.dumps(expected, sort_keys=True)
        client.finish()


@pytest.mark.parametrize("value", LITERALS)
def test_workspace_builder_rejects_non_objects(tmp_path, value):
    with pytest.raises(TypeError, match="object for arguments"):
        workspace_arguments(tmp_path, value)


@pytest.mark.parametrize("value", LITERALS)
def test_modern_builder_rejects_non_object_params(value):
    with pytest.raises(TypeError, match="object for params"):
        with_modern_metadata(value)


@pytest.mark.parametrize("value", LITERALS)
def test_modern_builder_rejects_non_object_metadata(value):
    with pytest.raises(TypeError, match="object for _meta"):
        with_modern_metadata({"_meta": value})


def test_workspace_builder_preserves_explicit_fields(tmp_path):
    arguments = {"path": "Main.lean", "version": 0}
    assert workspace_arguments(tmp_path, arguments) == {
        "workspace": {"root": str(tmp_path.resolve())},
        "path": "Main.lean",
        "version": 0,
    }
    assert arguments == {"path": "Main.lean", "version": 0}


def test_workspace_builder_preserves_ownership_of_an_explicit_workspace(tmp_path):
    with pytest.raises(ValueError, match="without workspace"):
        workspace_arguments(tmp_path, {"workspace": None})


@pytest.mark.parametrize(
    "key",
    [
        "io.modelcontextprotocol/protocolVersion",
        "io.modelcontextprotocol/clientCapabilities",
        "io.modelcontextprotocol/clientInfo",
        "io.modelcontextprotocol/logLevel",
    ],
)
def test_modern_builder_rejects_reserved_metadata(key):
    with pytest.raises(ValueError, match=key):
        with_modern_metadata({"_meta": {key: None}})


def test_modern_builder_preserves_nonreserved_fields():
    params = {"name": "beam_version", "_meta": {"progressToken": 0}}
    assert with_modern_metadata(params, log_level="info") == {
        "name": "beam_version",
        "_meta": {
            "progressToken": 0,
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": {},
            "io.modelcontextprotocol/clientInfo": {"name": "lean-beam-mcp-test", "version": "0"},
            "io.modelcontextprotocol/logLevel": "info",
        },
    }
    assert params == {"name": "beam_version", "_meta": {"progressToken": 0}}
