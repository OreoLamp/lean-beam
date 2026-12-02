# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import importlib.util
from pathlib import Path
import subprocess
from unittest.mock import Mock

import pytest


pytestmark = pytest.mark.unit


@pytest.fixture
def broker_fixture(monkeypatch):
    tests = Path(__file__).resolve().parents[1]
    monkeypatch.syspath_prepend(str(tests))
    spec = importlib.util.spec_from_file_location("save_finalization", tests / "test-save-finalization.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@pytest.mark.parametrize(("exit_status", "expected", "killed"), [
    (7, "daemon exited with status 7", False),
    (subprocess.TimeoutExpired("fixture", 5), "daemon required a forced kill", True),
])
def test_shutdown_reply_does_not_hide_exit_failure(
    broker_fixture, tmp_path, monkeypatch, exit_status, expected, killed,
):
    request = Mock(return_value={"ok": True})
    monkeypatch.setattr(broker_fixture, "request", request)
    proc = Mock()
    proc.poll.return_value = None
    proc.wait.side_effect = [exit_status, 0]
    with pytest.raises(RuntimeError, match=expected):
        broker_fixture.stop_broker(proc, 123, tmp_path)
    request.assert_called_once_with(123, "shutdown", wait_seconds=3)
    assert (tmp_path / "release").is_file()
    assert proc.kill.called == killed
