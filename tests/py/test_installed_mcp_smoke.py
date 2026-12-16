# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The installed MCP smoke rejects incomplete evidence, and its entry point reports failures to its caller."""

import json
import re
import sys
from pathlib import Path

import pytest
from beam_test import REPO_ROOT
from beam_test import installed_mcp_smoke as smoke
from beam_test.env import case_environment
from beam_test.processes import run
from beam_test.scratch import write_stub_command

ADAPTER = REPO_ROOT / "tests/lib/installed-mcp-smoke.py"
FAKE_SERVER = Path(__file__).resolve().parent / "fixtures/fake_installed_mcp.py"

MISSING = smoke.MISSING_SOURCE
UNSUPPORTED = "inputs/notes.txt"
REASON = "not a .lean source file"


def tool_result(text, *, error=False):
    return {"isError": error, "content": [{"type": "text", "text": text}]}


def test_sync_reports_its_version_and_requires_one():
    assert smoke.check_sync(tool_result("v3\nsave_ready: true")) == 3
    with pytest.raises(AssertionError, match="lean_sync missing its version line"):
        smoke.check_sync(tool_result("version: 3\nsave_ready: true"))


def test_discovery_requires_the_modern_version():
    smoke.check_discovery({"supportedVersions": ["2026-07-28"]})
    with pytest.raises(AssertionError):
        smoke.check_discovery({"supportedVersions": ["2025-11-25"]})


def missing_error(text=f"error: invalidParams\nmessage: missing {MISSING}", *, error=True):
    return tool_result(text, error=error)


def test_source_errors_accept_invalid_params_naming_the_path():
    smoke.check_source_error(missing_error(), "missing-file", MISSING)
    unsupported = tool_result(f"error: invalidParams\nmessage: {UNSUPPORTED} is {REASON}", error=True)
    smoke.check_source_error(unsupported, "unsupported-source", UNSUPPORTED, REASON)


@pytest.mark.parametrize(
    ("failure", "path", "reason", "message"),
    [
        pytest.param(
            missing_error(error=False), MISSING, None, "expected one text block with isError True", id="accepted"
        ),
        pytest.param(
            missing_error(f"error: workerExited\nmessage: missing {MISSING}"),
            MISSING,
            None,
            "unexpected missing-file error code",
            id="wrong-code",
        ),
        pytest.param(
            missing_error("error: invalidParams\nmessage: missing source"),
            MISSING,
            None,
            "missing-file error omitted path",
            id="path",
        ),
        pytest.param(missing_error(), MISSING, "is unreadable", "missing-file error omitted reason", id="reason"),
    ],
)
def test_source_errors_reject_incomplete_evidence(failure, path, reason, message):
    with pytest.raises(AssertionError, match=re.escape(message)):
        smoke.check_source_error(failure, "missing-file", path, reason)


def test_rejected_reply_still_settles_the_server(spawn, tmp_path):
    # The unit leak detector fails this case if the client leaves its server running.
    with pytest.raises(AssertionError):
        smoke.smoke(
            [sys.executable, FAKE_SERVER, "missing-accepted"],
            tmp_path,
            "Main.lean",
            [],
            modern=False,
            server_trace=False,
            timeout=5,
            env=case_environment(tmp_path / "environment"),
        )


def run_adapter(tmp_path, mode, *options):
    # The CLI takes one executable path, as the installer suite passes the installed server.
    fake = str(FAKE_SERVER)
    run_fake = f"import runpy, sys\nsys.argv = [{fake!r}, {mode!r}]\nrunpy.run_path({fake!r}, run_name='__main__')\n"
    server = write_stub_command(tmp_path, "fake-mcp", run_fake)
    project = tmp_path / "project"
    project.mkdir()
    env = case_environment(tmp_path / "environment")
    command = [sys.executable, ADAPTER, server, project, "--timeout", "5", *options]
    result = run(command, env=env, timeout=30, scratch=tmp_path)
    assert not list(project.iterdir()), "the smoke left its inputs or child environments behind"
    return result


@pytest.mark.on("posix")
def test_cli_reports_both_protocol_families_as_json(spawn, tmp_path):
    result = run_adapter(tmp_path, "success")
    assert (result.returncode, result.stderr) == (0, ""), result.stderr
    assert json.loads(result.stdout) == {"ok": True, "versions": {"legacy": 1, "modern": 1}}


@pytest.mark.on("posix")
def test_cli_traced_failure_exits_nonzero_with_server_stderr(spawn, tmp_path):
    result = run_adapter(tmp_path, "early-exit", "--server-trace")
    assert result.returncode != 0
    assert result.stdout == ""
    assert "stdout ended first" in result.stderr
    assert "fixture discovery stderr" in result.stderr
