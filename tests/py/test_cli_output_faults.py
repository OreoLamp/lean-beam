# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""CLI output faults: a failing stderr never changes a completed reply. Observed at the process
boundary through `beam-cli-fixture`, whose stderr fails on command, against a fake broker on loopback
(`beam_test.cli_fixture`). A failing stdout is owned in process by
`cli.presentation.final-response-write`.
"""

import threading
from types import SimpleNamespace

import pytest
from beam_test.cli_fixture import EVENT_PAYLOADS, WAIT, fake_broker, read_line, reply_frame, save_receipt
from beam_test.json_wire import decode_json, same_json_scalar
from beam_test.pipe_lines import PipeLineReader


@pytest.fixture
def exchange(fixture_cli, execution_env, loopback):
    """Run a `save_olean` request against a fake broker that replies with `response`.

    With a `stderr-*` stream the broker first sends one `event_kind` event and holds its reply until
    the fixture's failing stderr acknowledges the failure on stdout, so no timing is assumed.
    """

    def run(stream, response, event_kind="diagnostic"):
        failed = threading.Event()

        def script(connection, request, release):
            if stream.startswith("stderr-"):
                connection.sendall(reply_frame(request, event_kind, EVENT_PAYLOADS[event_kind]))
                if not failed.wait(WAIT):
                    raise TimeoutError("stderr writer never failed")
            if response is not None:
                connection.sendall(reply_frame(request, "response", response))

        env = dict(
            execution_env, BEAM_PROGRESS="1" if event_kind == "fileProgress" else "0", BEAM_REQUEST_ID="writer-test"
        )
        with (
            fake_broker(script) as broker,
            fixture_cli.spawn("--blocked-output", stream, str(broker.port), env=env) as child,
        ):
            try:
                if stream.startswith("stderr-"):
                    marker = read_line(PipeLineReader(child.stdout), "stderr failure acknowledgement")
                    assert marker == b"fixture stderr failed\n"
                failed.set()
                stdout, stderr = child.communicate(timeout=10)
            finally:
                failed.set()
        request = broker.requests[0]
        assert (request["clientRequestId"], request["op"], request["path"]) == (
            "writer-test",
            "save_olean",
            "Main.lean",
        )
        stderr = stderr.decode("utf-8")
        assert "uncaught exception:" not in stderr
        return SimpleNamespace(returncode=child.returncode, stdout=stdout, stderr=stderr)

    return run


def completed_reply(result, *, ok):
    reply = decode_json(result.stdout)
    assert reply["ok"] is ok
    assert reply["client_request_id"] == "writer-test"
    return reply["result"] if ok else reply["error"]


def assert_saved_identity(saved):
    assert saved["path"] == "Main.lean"
    assert saved["source_hash"] == "saved-source"


@pytest.mark.parametrize("event_kind", ["diagnostic", "workspaceOutput", "fileProgress"])
def test_optional_stderr_failure_preserves_completed_receipt(exchange, event_kind):
    result = exchange("stderr-fails", {"ok": True, "result": save_receipt()}, event_kind)
    assert result.returncode == 0, result.stderr
    assert_saved_identity(completed_reply(result, ok=True))


def test_optional_stderr_flush_failure_preserves_completed_receipt(exchange):
    result = exchange("stderr-flush-fails", {"ok": True, "result": save_receipt()})
    assert result.returncode == 0, result.stderr
    assert_saved_identity(completed_reply(result, ok=True))
    assert "fixture diagnostic" in result.stderr


def test_incomplete_progress_survives_failed_display_in_the_result(exchange):
    response = {"ok": True, "result": save_receipt(), "fileProgress": {"updates": 4, "done": False}}
    result = exchange("stderr-fails", response)
    assert result.returncode == 0, result.stderr
    reply = decode_json(result.stdout)
    assert reply["ok"] is True
    progress = reply["result"]["document_progress"]
    assert same_json_scalar(progress["updates"], 4), progress
    assert progress["done"] is False
    assert "document_progress" not in reply


def test_recovered_stderr_explains_display_failure_without_changing_result(exchange):
    result = exchange("stderr-fails-once", {"ok": True, "result": save_receipt()})
    assert result.returncode == 0, result.stderr
    assert_saved_identity(completed_reply(result, ok=True))
    assert "beam[writer-test]: some workspace output could not be displayed" in result.stderr
    assert "request outcome is unchanged" in result.stderr


def test_optional_stderr_failure_preserves_committed_error_receipt(exchange):
    response = {
        "ok": False,
        "error": {
            "code": "contentModified",
            "message": "checkpoint saved, document changed",
            "data": {"reason": "savedDocumentChanged", "saved": save_receipt(), "closed": False},
        },
    }
    result = exchange("stderr-fails", response)
    assert result.returncode == 1, result.stderr
    error = completed_reply(result, ok=False)
    assert error["code"] == "contentModified"
    assert error["data"]["closed"] is False
    assert_saved_identity(error["data"]["saved"])


def test_optional_stderr_failure_preserves_unconfirmed_delivery(exchange):
    result = exchange("stderr-fails", None)
    assert result.returncode == 1, result.stderr
    error = completed_reply(result, ok=False)
    assert error["code"] == "brokerUnavailable"
    assert error["data"]["operation_may_have_completed"] is True
    assert "operation may have completed" in error["message"]
