# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import subprocess
from unittest.mock import Mock, call

import pytest
from beam_test import standalone_broker
from beam_test.standalone_broker import stop_standalone_broker

pytestmark = pytest.mark.unit


@pytest.fixture
def daemon():
    proc = Mock()
    proc.poll.return_value = None
    proc.wait.return_value = 0
    return proc


@pytest.mark.parametrize(
    ("exit_status", "expected", "killed"),
    [
        (7, "daemon exited with status 7", False),
        (subprocess.TimeoutExpired("fixture", 5), "daemon required a forced kill", True),
    ],
)
def test_shutdown_reply_does_not_hide_exit_failure(monkeypatch, daemon, exit_status, expected, killed):
    request = Mock(return_value={"ok": True, "result": {"shutdown": True}})
    monkeypatch.setattr(standalone_broker, "request", request)
    daemon.wait.side_effect = [exit_status, 0]
    with pytest.raises(RuntimeError, match=expected):
        stop_standalone_broker(daemon, 123, log="daemon.log")
    request.assert_called_once_with(123, {"op": "shutdown"}, timeout=3)
    assert daemon.kill.called == killed
    assert daemon.wait.call_args_list == [call(timeout=5)] * (2 if killed else 1)


@pytest.mark.parametrize(
    "response",
    [
        {"ok": True},
        {"ok": True, "result": {"shutdown": 1}},
        {"ok": 1, "result": {"shutdown": True}},
        {"ok": True, "result": {"shutdown": True}, "error": {}},
    ],
)
def test_shutdown_requires_a_boolean_success_receipt(monkeypatch, daemon, response):
    monkeypatch.setattr(standalone_broker, "request", Mock(return_value=response))
    with pytest.raises(RuntimeError, match="daemon rejected shutdown"):
        stop_standalone_broker(daemon, 123, log="daemon.log")
    daemon.wait.assert_called_once_with(timeout=5)
    daemon.kill.assert_not_called()


def test_shutdown_transport_failure_keeps_exit_evidence(monkeypatch, daemon):
    monkeypatch.setattr(standalone_broker, "request", Mock(side_effect=EOFError("truncated final frame")))
    daemon.wait.return_value = 7
    with pytest.raises(RuntimeError, match=r"truncated final frame.*daemon exited with status 7"):
        stop_standalone_broker(daemon, 123, log="daemon.log")


def test_ready_daemon_with_acknowledgement_and_clean_exit(monkeypatch, daemon):
    monkeypatch.setattr(standalone_broker, "request", Mock(return_value={"ok": True, "result": {"shutdown": True}}))
    stop_standalone_broker(daemon, 123, log="daemon.log")
    assert daemon.mock_calls == [call.poll(), call.wait(timeout=5)]


def test_unready_daemon_is_killed_and_reaped_without_a_request(monkeypatch, daemon):
    request = Mock()
    monkeypatch.setattr(standalone_broker, "request", request)
    stop_standalone_broker(daemon, None, log="daemon.log")
    request.assert_not_called()
    assert daemon.mock_calls == [call.poll(), call.kill(), call.wait(timeout=5)]


def test_reap_is_attempted_even_if_kill_fails(monkeypatch, daemon):
    request = Mock()
    monkeypatch.setattr(standalone_broker, "request", request)
    daemon.kill.side_effect = PermissionError("fixture could not send kill")
    daemon.wait.side_effect = subprocess.TimeoutExpired("fixture", 5)
    with pytest.raises(RuntimeError, match=r"fixture could not send kill.*Cleanup also failed") as failure:
        stop_standalone_broker(daemon, None, log="daemon.log")
    assert "timed out after 5 seconds" in str(failure.value)
    request.assert_not_called()
    daemon.wait.assert_called_once_with(timeout=5)
