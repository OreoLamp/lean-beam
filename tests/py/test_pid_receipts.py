# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""PID readiness accepts published, positive PIDs and exposes genuine read failures."""

import ctypes
from pathlib import Path
from unittest.mock import Mock, patch

import pytest
from beam_test import pid_receipts
from beam_test.pid_receipts import _windows_read, read_pid_receipt

pytestmark = pytest.mark.unit


@pytest.mark.parametrize(
    ("files", "expected"),
    [
        pytest.param({}, None, id="no-receipts"),
        pytest.param({"helper.pid": "123", "descendant.pid.tmp": ""}, None, id="empty-unpublished-file"),
        pytest.param({"helper.pid": "123", "descendant.pid.tmp": "45"}, None, id="unpublished-pid"),
        pytest.param({"helper.pid": "123", "descendant.pid": ""}, None, id="empty-published-file"),
        pytest.param({"helper.pid": "123", "descendant.pid": "0"}, None, id="zero-pid"),
        pytest.param({"helper.pid": "123", "descendant.pid": "-9"}, None, id="negative-pid"),
        pytest.param({"helper.pid": "123", "descendant.pid": "45"}, [123, 45], id="two-published-pids"),
    ],
)
def test_only_complete_published_receipts_signal_readiness(tmp_path, files, expected):
    for name, text in files.items():
        (tmp_path / name).write_text(text, encoding="ascii")
    assert pid_receipts.read_helper_pids(tmp_path) == expected


def test_read_and_missing(tmp_path):
    path = tmp_path / "receipt.pid"
    with pytest.raises(FileNotFoundError):
        read_pid_receipt(path)
    path.write_text("123", encoding="ascii")
    assert read_pid_receipt(path) == "123"


def test_access_failure_is_not_pending_or_retried(monkeypatch, tmp_path):
    error = PermissionError(13, "denied")
    read = Mock(side_effect=error)
    monkeypatch.setattr(pid_receipts, "read_pid_receipt", read)
    with pytest.raises(PermissionError) as caught:
        pid_receipts.read_helper_pids(tmp_path)
    assert caught.value is error
    read.assert_called_once_with(tmp_path / "helper.pid")


def test_native_handle_closed_on_read_failure():
    api = Mock()
    api.CreateFileW.return_value = 42
    error = OSError("read failed")
    api.ReadFile.side_effect = error
    api.CloseHandle.return_value = False
    with patch("beam_test.pid_receipts._windows_api", return_value=api), pytest.raises(OSError) as caught:
        _windows_read(Path("unused"))
    assert caught.value is error
    api.CloseHandle.assert_called_once_with(42)


def test_native_read_error_captured_before_close():
    api = Mock()
    api.CreateFileW.return_value = 42
    api.ReadFile.return_value = False
    error = OSError("native read failed")
    with (
        patch("beam_test.pid_receipts._windows_api", return_value=api),
        patch.object(ctypes, "get_last_error", return_value=5, create=True),
        patch.object(ctypes, "WinError", return_value=error, create=True) as winerror,
        pytest.raises(OSError) as caught,
    ):
        _windows_read(Path("unused"))
    assert caught.value is error
    winerror.assert_called_once_with(5)
    api.CloseHandle.assert_called_once_with(42)


def test_native_short_reads_and_successful_close():
    from ctypes import wintypes

    api = Mock()
    api.CreateFileW.return_value = 42
    parts = iter([b"12", b"3", b""])

    def read(handle, buffer, length, count, overlapped):
        data = next(parts)
        ctypes.memmove(buffer, data, len(data))
        ctypes.cast(count, ctypes.POINTER(wintypes.DWORD)).contents.value = len(data)
        return True

    api.ReadFile.side_effect = read
    with patch("beam_test.pid_receipts._windows_api", return_value=api):
        assert _windows_read(Path("unused")) == "123"
    api.CloseHandle.assert_called_once_with(42)
