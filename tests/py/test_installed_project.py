# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import pytest
from beam_test.installed_project import InstalledProject

pytestmark = pytest.mark.unit


def project(tmp_path, stdout, status):
    """Install a stand-in CLI wrapper that writes fixed stdout bytes and exits with `status`."""
    installation = tmp_path / "installation"
    wrapper = installation / "bin/lean-beam"
    wrapper.parent.mkdir(parents=True)
    (installation / "reply").write_bytes(stdout)
    wrapper.write_text(f'#!/bin/sh\ncat "{installation / "reply"}"\nexit {status}\n', encoding="utf-8")
    wrapper.chmod(0o755)
    case = InstalledProject(tmp_path, "case", installation, {"lean": "sdk/bin/lean", "toolchain": "fixture"})
    case.root.mkdir(parents=True)
    return case


@pytest.mark.parametrize(
    ("stdout", "status", "expected"),
    [
        (b'{"ok":true,"result":{"label":"\xce\xb1"}}\n', 0, {"ok": True, "result": {"label": "α"}}),
        (b'{"ok":false,"error":{"code":"invalidParams"}}\n', 1, {"ok": False, "error": {"code": "invalidParams"}}),
    ],
)
def test_cli_reply_agrees_with_exit_status(tmp_path, stdout, status, expected):
    assert project(tmp_path, stdout, status).beam("status") == expected


@pytest.mark.parametrize(
    ("stdout", "status"),
    [
        # Invalid UTF-8 inside a JSON string; a lossy decode would accept U+FFFD.
        (b'{"ok":true,"result":{"label":"\xff"}}\n', 0),
        (b'{"ok":true,"result":{},"result":{}}\n', 0),
        (b'{"ok":true,"result":{}}\n', 1),
        (b'{"ok":false,"error":{}}\n', 0),
        (b'{"ok":1,"result":{}}\n', 0),
        (b'{"ok":true,"result":{},"error":{}}\n', 0),
    ],
)
def test_cli_reply_rejects_lossy_or_misaligned_output(tmp_path, stdout, status):
    with pytest.raises(AssertionError):
        project(tmp_path, stdout, status).beam("status")
