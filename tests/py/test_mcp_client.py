# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The `mcp` client: what its process and installed callers rely on.

Against a scripted peer: responses read by ID in any order, notifications kept in order, a deadline
or EOF that ends a wait with the client's context, and `finish` refusing an unclean exchange,
including a malformed frame after the last response read and output a descendant keeps open. The
text lookups are pinned to renderer samples; the text grammar itself is owned by `mcp.render.*`.
"""

import pytest
from beam_test.mcp import call_tool, field, section, version

REQUESTS_THEN = """
first, second = (json.loads(sys.stdin.readline()) for _ in range(2))
print(json.dumps({"jsonrpc": "2.0", "method": "notifications/message", "params": {"n": 1}}), flush=True)
"""


def test_responses_are_read_by_id_in_any_order_and_notifications_in_arrival_order(mcp_child):
    action = (
        REQUESTS_THEN
        + """
print(json.dumps({"jsonrpc": "2.0", "method": "notifications/message", "params": {"n": 2}}), flush=True)
for request in (second, first):
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": request["method"]}), flush=True)
"""
    )
    with mcp_child(action) as client:
        first = client.send_request("one")
        second = client.send_request("two", request_id="two")
        assert client.read_response(first) == {"jsonrpc": "2.0", "id": first, "result": "one"}
        assert client.read_response(second)["result"] == "two"
        assert [n["params"]["n"] for n in client.notifications] == [1, 2]
        client.finish()


def test_ids_match_exactly_and_are_not_reused(mcp_child):
    action = """
request = json.loads(sys.stdin.readline())
print(json.dumps({"jsonrpc": "2.0", "id": str(request["id"]), "result": "reply"}), flush=True)
time.sleep(5)
"""
    with mcp_child(action) as client:
        request = client.send_request("one")
        # A reply to `"1"` answers no outstanding request: the reader stops on it.
        with pytest.raises(AssertionError, match="stdout ended first"):
            client.read_response(request, timeout=3)
        assert "response to no outstanding request" in client.context()
        with pytest.raises(AssertionError, match="already used"):
            client.send_request("again", request_id=request)


def test_a_wait_ends_at_its_deadline_with_the_client_context(mcp_child):
    with mcp_child("sys.stdin.readline(); time.sleep(10)") as client:
        request = client.send_request("held")
        with pytest.raises(
            AssertionError, match=r"response to 1: not within the deadline[\s\S]*unanswered requests: \['1'\]"
        ):
            client.read_response(request, timeout=0.2)


def test_a_wait_ends_when_the_server_closes_stdout(mcp_child):
    with mcp_child("sys.stdin.readline(); print('closing', file=sys.stderr, flush=True)") as client:
        request = client.send_request("dropped")
        with pytest.raises(AssertionError, match=r"stdout ended first[\s\S]*stderr tail:\nclosing"):
            client.read_response(request)


@pytest.mark.parametrize(
    ("action", "requests", "read", "unanswered", "expected"),
    [
        pytest.param("reply()", 1, 1, (), None, id="clean"),
        pytest.param("reply(); sys.exit(3)", 1, 1, (), "exit 3", id="exit-status"),
        pytest.param("reply(); print('noise', file=sys.stderr)", 1, 1, (), "noise", id="stderr"),
        pytest.param("sys.stdin.readline()", 1, 0, (), r"unanswered requests: \['1'\]", id="unanswered"),
        pytest.param("sys.stdin.readline()", 1, 0, (1,), None, id="declared-unanswered"),
        pytest.param("reply(); reply()", 2, 1, (), "unread responses", id="unread"),
        pytest.param(
            'reply(); print(json.dumps({"jsonrpc": "2.0", "id": None, "result": 1}), flush=True)',
            1,
            1,
            (),
            "reader error: stdout: MCP request ID must be a string or integer, got None",
            id="null-id",
        ),
        pytest.param(
            "request = json.loads(sys.stdin.readline())\n"
            'print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": 1, "error": {}}), flush=True)',
            1,
            0,
            (1,),
            "reader error: stdout: a response holds exactly one of result and error",
            id="result-and-error",
        ),
        pytest.param(
            'reply(); print(json.dumps({"jsonrpc": "2.0", "method": "m", "id": 9, "result": 1, "error": {}}))',
            1,
            1,
            (),
            "reader error: stdout: a notification or request has a string method and no result or error",
            id="method-and-response",
        ),
        pytest.param(
            # A descendant inherits the server's pipes and outlives it.
            'reply(); subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])',
            1,
            1,
            (),
            "output still open after exit",
            id="inherited-pipes",
        ),
    ],
)
def test_finish_requires_a_clean_exchange(mcp_child, action, requests, read, unanswered, expected):
    with mcp_child(action) as client:
        ids = [client.send_request("call") for _ in range(requests)]
        for request in ids[:read]:
            client.read_response(request)
        if expected is None:
            client.finish(unanswered=unanswered)
        else:
            with pytest.raises(AssertionError, match=expected):
                client.finish(unanswered=unanswered)


def test_close_stops_a_server_that_did_not_exit(mcp_child):
    # The unit leak detector fails this case if the server survives the block.
    with mcp_child("time.sleep(30)") as client:
        assert client.proc.poll() is None
    assert client.proc.poll() is not None


def test_call_tool_returns_the_single_text_block(mcp_child):
    action = """
request = json.loads(sys.stdin.readline())
result = {"isError": True, "content": [{"type": "text", "text": "error: invalidInput"}]}
print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
"""
    with mcp_child(action) as client:
        assert call_tool(client, "lean_sync", {"path": "A.lean"}, error=True) == "error: invalidInput"
        client.finish()


SYNC = "v1\nsave_ready: true\ncounts: 1 info\n\n[diagnostics]\n1:0-1:6: information\n  first\n\n  second"
ERROR = (
    "error: syncBarrierIncomplete\nmessage: first line\n  second line\n\n  after a blank\n\n"
    "[save_deps]\nA\tB\n\n[recovery_plan]\nlean_save A"
)


@pytest.mark.parametrize(
    ("text", "name", "expected"),
    [
        pytest.param(SYNC, "save_ready", "true", id="flag"),
        pytest.param(SYNC, "counts", "1 info", id="value"),
        pytest.param(SYNC, "information", None, id="not-in-a-section"),
        pytest.param(ERROR, "message", "first line\nsecond line\n\nafter a blank", id="continuation"),
        pytest.param(ERROR, "error", "syncBarrierIncomplete", id="before-continuation"),
        pytest.param(ERROR, "missing", None, id="missing"),
    ],
)
def test_field_reads_one_header_value(text, name, expected):
    assert field(text, name) == expected


def test_section_and_version_lookups():
    assert version(SYNC) == 1 and version(ERROR) is None
    assert section(SYNC, "diagnostics") == "1:0-1:6: information\n  first\n\n  second"
    assert section(ERROR, "save_deps") == "A\tB"
    assert section(ERROR, "recovery_plan") == "lean_save A"
    assert section(SYNC, "sync") is None
