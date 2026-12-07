# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""Qualify real Windows file sharing under the native job's system Python."""

import ctypes
import os
import tempfile
import unittest
from contextlib import contextmanager
from pathlib import Path

from beam_test.pid_receipts import _windows_api, read_helper_pids, read_pid_receipt
from beam_test.test_env import prepare_legacy_python


@unittest.skipUnless(os.name == "nt", "requires real Windows file sharing")
class WindowsReceiptsTest(unittest.TestCase):
    @contextmanager
    def hold(self, path, access, sharing):
        api = _windows_api()
        handle = api.CreateFileW(str(path), access, sharing, None, 3, 0x80, None)
        if handle == ctypes.c_void_p(-1).value:
            raise ctypes.WinError(ctypes.get_last_error())
        try:
            yield
        finally:
            self.assertTrue(api.CloseHandle(handle))

    def test_delete_handle_reproduces_old_reader_failure(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "helper.pid").write_text("123", encoding="ascii")
            path = root / "descendant.pid"
            path.write_text("456", encoding="ascii")
            # DELETE access models the handle still open after publishing a rename.
            with self.hold(path, 0x10000, 7):
                with self.assertRaises(PermissionError):
                    path.read_text(encoding="ascii")
                self.assertEqual(read_helper_pids(root), [123, 456])

    def test_denied_read_sharing_still_fails(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "receipt.pid"
            path.write_text("123", encoding="ascii")
            with self.hold(path, 0x40000000, 0):
                with self.assertRaises(OSError) as caught:
                    read_pid_receipt(path)
                self.assertEqual(caught.exception.winerror, 32)

    def test_success_closes_reader(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "receipt.pid"
            path.write_text("123", encoding="ascii")
            self.assertEqual(read_pid_receipt(path), "123")
            # This exclusive open would fail if the read handle leaked.
            with self.hold(path, 0x80000000, 0):
                pass


if __name__ == "__main__":
    prepare_legacy_python()
    unittest.main()
