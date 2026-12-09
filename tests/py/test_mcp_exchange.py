# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check tracked request identity, reader handoff, and MCP frame validation."""

import os
import re
import threading
from concurrent.futures import ThreadPoolExecutor

import pytest

pytestmark = pytest.mark.unit


def test_reading_unknown_id_fails_without_waiting(mcp_child):
    with mcp_child("sys.stdin.read()") as client, pytest.raises(RuntimeError, match="unknown MCP request id"):
        client.read_response("unknown", timeout=0)


@pytest.mark.parametrize("request_id", [True, 1.0])
def test_tracked_id_has_a_canonical_type(mcp_child, request_id):
    with mcp_child("sys.stdin.read()") as client:
        with pytest.raises(RuntimeError, match="MCP request id must be a string or integer"):
            client.send_request("fixture", request_id=request_id)
        client.finish()


def test_automatic_ids_skip_explicit_ids(mcp_child):
    with mcp_child("reply(); reply(); sys.stdin.read()") as client:
        explicit = client.send_request("fixture", request_id=1)
        automatic = client.send_request("fixture")
        assert [client.read_response(request)["id"] for request in (explicit, automatic)] == [1, 2]
        client.finish()


@pytest.mark.parametrize("consume", [False, True], ids=["outstanding", "consumed"])
def test_ordinary_requests_require_fresh_ids(mcp_child, consume):
    with mcp_child("reply(); sys.stdin.read()") as client:
        request = client.send_request("fixture", request_id="once")
        if consume:
            client.read_response(request)
        with pytest.raises(RuntimeError, match="MCP request id must be fresh"):
            client.send_request("fixture", request_id=request)
        if not consume:
            client.read_response(request)
        client.finish()


@pytest.mark.parametrize("failure", ["encode", "closed"])
def test_request_rejected_before_writing_is_never_sent(mcp_child, failure):
    with mcp_child("assert not sys.stdin.read()") as client:
        if failure == "encode":
            with pytest.raises(TypeError, match="not JSON serializable"):
                client.send_request("fixture", {"object": object()}, request_id=7)
        else:
            client.close_input()
            with pytest.raises(RuntimeError, match=r"exited before request|stdin is closing"):
                client.send_request("fixture", request_id=7)
        with pytest.raises(RuntimeError, match="7 was never sent"):
            client.read_response(7, timeout=0)
        client.finish()


def test_partial_request_write_has_uncertain_delivery(mcp_child, tmp_path):
    with mcp_child("assert sys.stdin.buffer.read(1) == b'{'; Path('started').touch()") as client:
        with pytest.raises(RuntimeError, match="writing MCP stdin failed; delivery is unconfirmed"):
            client.send_request("fixture", {"text": "x" * (4 * 1024 * 1024)}, request_id=5)
        assert (tmp_path / "started").exists()


@pytest.mark.skipif(os.name != "posix", reason="manual deadline reads use POSIX pipe readiness")
def test_manual_reader_accounts_for_replies_across_handoff(mcp_child):
    replies = b'{"jsonrpc":"2.0","id":2,"result":"second"}\n{"jsonrpc":"2.0","id":1,"result":"first"}\n'
    with mcp_child(
        f"sys.stdin.readline(); sys.stdin.readline(); os.write(1, {replies!r}); sys.stdin.read()", drain_stdout=False
    ) as client:
        first = client.send_request("first")
        second = client.send_request("second")
        assert client.read_response(first)["result"] == "first"
        client.start_stdout_reader()
        assert client.read_response(second)["result"] == "second"
        with pytest.raises(RuntimeError, match="already consumed"):
            client.read_response(first, timeout=0)
        client.finish()


@pytest.mark.skipif(os.name != "posix", reason="manual deadline reads use POSIX pipe readiness")
def test_background_reader_cannot_start_during_manual_read(mcp_child, monkeypatch):
    with mcp_child("reply(); sys.stdin.read()", drain_stdout=False) as client:
        request = client.send_request("fixture")
        entered = threading.Event()
        release = threading.Event()
        read_line = client.stdout_lines.read_line

        def held_read(*, deadline=None):
            entered.set()
            assert release.wait(3)
            return read_line(deadline=deadline)

        monkeypatch.setattr(client.stdout_lines, "read_line", held_read)
        with ThreadPoolExecutor(max_workers=1) as executor:
            response = executor.submit(client.read_response, request)
            try:
                assert entered.wait(3)
                with pytest.raises(RuntimeError, match="already has a manual reader"):
                    client.start_stdout_reader()
            finally:
                release.set()
            assert response.result(timeout=3)["result"] == "reply"
        client.finish()


def test_tracked_stdout_rejects_unterminated_reply_at_eof(mcp_child):
    frame = b'{"jsonrpc":"2.0","id":1,"result":"reply"}'
    with (
        mcp_child(f"sys.stdin.readline(); os.write(1, {frame!r})") as client,
        pytest.raises(RuntimeError, match="unterminated JSON frame"),
    ):
        client.request("fixture")


@pytest.mark.skipif(os.name != "posix", reason="manual deadline reads use POSIX pipe readiness")
def test_manual_tracking_checks_wire_version(mcp_child):
    frame = b'{"jsonrpc":"1.0","id":1,"result":"reply"}\n'
    with (
        mcp_child(f"sys.stdin.readline(); os.write(1, {frame!r})", drain_stdout=False) as client,
        pytest.raises(RuntimeError, match=re.escape("expected a JSON-RPC 2.0 object")),
    ):
        client.request("fixture")
