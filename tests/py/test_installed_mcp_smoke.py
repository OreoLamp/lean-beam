# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The installed MCP smoke accepts only complete replies, and its entry point reports failures to its caller."""

import json
import re
import sys
from pathlib import Path

import pytest
from beam_test import REPO_ROOT
from beam_test import installed_mcp_smoke as smoke
from beam_test.fixture_files import write_stub_command
from beam_test.process_watchdog import run_with_watchdog
from beam_test.test_env import prepare_execution_environment

pytestmark = pytest.mark.unit
ADAPTER = REPO_ROOT / "tests/lib/installed-mcp-smoke.py"
FAKE_SERVER = Path(__file__).resolve().parent / "fixtures/fake_installed_mcp.py"

ENVELOPE = {"resultType": "complete", "_meta": {"io.modelcontextprotocol/serverInfo": {"name": "lean-beam-mcp"}}}
MISSING = smoke.MISSING_SOURCE
UNSUPPORTED = "inputs/notes.txt"
REASON = "not a .lean source file"
REJECTED = (RuntimeError, AssertionError, ValueError)


def tool_result(text, *, error=False, **changes):
    return {"isError": error, "content": [{"type": "text", "text": text}], **ENVELOPE, **changes}


def without_envelope(result):
    return {key: value for key, value in result.items() if key not in ENVELOPE}


@pytest.mark.parametrize("modern", [True, False], ids=["modern", "legacy"])
@pytest.mark.parametrize(
    ("text", "summary"),
    [
        pytest.param("v1\nsave_ready: true", {"done": True, "updates": 0}, id="complete"),
        pytest.param("v1\nprogress: incomplete (updates=0)", {"done": False, "updates": 0}, id="incomplete"),
        pytest.param("v1\nprogress: incomplete (updates=3)", {"done": False, "updates": 3}, id="updates"),
    ],
)
def test_sync_summarizes_progress(modern, text, summary):
    result = tool_result(text)
    assert smoke.check_sync(result if modern else without_envelope(result), modern=modern) == summary


@pytest.mark.parametrize(
    ("result", "message"),
    [
        pytest.param(tool_result("v1", isError="false"), "lean_sync expected isError=False", id="string-is-error"),
        pytest.param(tool_result("version: true\nsave_ready: true"), "lean_sync missing version payload", id="version"),
        pytest.param(tool_result("v1\nprogress: null"), "invalid progress header", id="null-progress"),
        pytest.param(
            tool_result("v1\nprogress: incomplete (updates=zero)"), "invalid progress header", id="invalid-progress"
        ),
        pytest.param(
            tool_result("v1\nprogress: incomplete (updates=0) junk"), "invalid progress header", id="trailing-junk"
        ),
        pytest.param(tool_result("v1", resultType="incomplete"), "lean_sync missing resultType", id="result-type"),
        pytest.param(tool_result("v1", _meta={}), "lean_sync missing serverInfo", id="server-info"),
    ],
)
def test_sync_rejects_malformed_results(result, message):
    with pytest.raises(REJECTED, match=re.escape(message)):
        smoke.check_sync(result, modern=True)


def test_legacy_sync_does_not_require_the_modern_envelope():
    assert smoke.check_sync(without_envelope(tool_result("v1")), modern=False) == {"done": True, "updates": 0}


@pytest.mark.parametrize(
    ("discovery", "message"),
    [
        pytest.param({"supportedVersions": ["2025-11-25"], **ENVELOPE}, "unexpected discovery response", id="version"),
        pytest.param({"supportedVersions": ["2026-07-28"]}, "server/discover missing resultType", id="envelope"),
    ],
)
def test_discovery_requires_the_modern_version_and_envelope(discovery, message):
    smoke.check_discovery({"supportedVersions": ["2026-07-28"], **ENVELOPE})
    with pytest.raises(REJECTED, match=re.escape(message)):
        smoke.check_discovery(discovery)


def missing_error(text=f"error: invalidParams\nmessage: missing {MISSING}", *, error=True, **changes):
    return tool_result(text, error=error, **changes)


def unsupported_error(text=f"error: invalidParams\nmessage: {UNSUPPORTED} is {REASON}", **changes):
    return tool_result(text, error=True, **changes)


def test_source_errors_accept_invalid_params_naming_the_path():
    smoke.check_source_error(missing_error(), "missing-file", MISSING, modern=True)
    smoke.check_source_error(unsupported_error(), "unsupported-source", UNSUPPORTED, REASON, modern=True)


@pytest.mark.parametrize(
    ("failure", "label", "path", "reason", "message"),
    [
        pytest.param(
            missing_error(error=False),
            "missing-file",
            MISSING,
            None,
            "missing-file error expected isError=True",
            id="missing-accepted",
        ),
        pytest.param(
            missing_error(f"error: workerExited\nmessage: missing {MISSING}"),
            "missing-file",
            MISSING,
            None,
            "unexpected missing-file error code",
            id="missing-wrong-code",
        ),
        pytest.param(
            missing_error(resultType="incomplete"),
            "missing-file",
            MISSING,
            None,
            "missing-file lean_sync missing resultType",
            id="missing-result-type",
        ),
        pytest.param(
            missing_error("error: invalidParams\nmessage: missing source"),
            "missing-file",
            MISSING,
            None,
            "missing-file error omitted path",
            id="missing-path",
        ),
        pytest.param(
            unsupported_error(f"error: invalidParams\nmessage: {UNSUPPORTED} is invalid"),
            "unsupported-source",
            UNSUPPORTED,
            REASON,
            "unsupported-source error omitted reason",
            id="unsupported-reason",
        ),
        pytest.param(
            unsupported_error(f"error: invalidParams\nmessage: unknown is {REASON}"),
            "unsupported-source",
            UNSUPPORTED,
            REASON,
            "unsupported-source error omitted path",
            id="unsupported-path",
        ),
    ],
)
def test_source_errors_reject_incomplete_evidence(failure, label, path, reason, message):
    with pytest.raises(REJECTED, match=re.escape(message)):
        smoke.check_source_error(failure, label, path, reason, modern=True)


def test_rejected_reply_still_settles_the_server(tmp_path):
    # The unit leak detector fails this case if the client leaves its server running.
    with pytest.raises(AssertionError, match="missing-file error expected isError=True"):
        smoke.smoke(
            [sys.executable, FAKE_SERVER, "missing-accepted"],
            tmp_path,
            "Main.lean",
            [],
            modern=False,
            server_trace=False,
            timeout=5,
        )


def run_adapter(tmp_path, mode, *options):
    # The CLI takes one executable path, as the installer suite passes the installed server.
    fake = str(FAKE_SERVER)
    run_fake = f"import runpy, sys\nsys.argv = [{fake!r}, {mode!r}]\nrunpy.run_path({fake!r}, run_name='__main__')\n"
    server = write_stub_command(tmp_path, "fake-mcp", run_fake)
    project = tmp_path / "project"
    project.mkdir()
    env = prepare_execution_environment(tmp_path / "environment")
    command = [sys.executable, ADAPTER, server, project, "--timeout", "5", *options]
    result = run_with_watchdog(command, env=env, timeout=30, scratch=tmp_path)
    # The adapter's client is out of reach of the in-process root registry.
    assert not list(Path(env["TMPDIR"]).glob("beam-mcp-environment-*")), result
    return result


@pytest.mark.skipif(sys.platform == "win32", reason="POSIX server launcher")
def test_cli_reports_both_protocol_families_as_json(tmp_path):
    result = run_adapter(tmp_path, "success")
    assert (result.returncode, result.stderr) == (0, ""), result.stderr
    progress = {"done": True, "updates": 0}
    assert json.loads(result.stdout) == {"ok": True, "progress": {"legacy": progress, "modern": progress}}


@pytest.mark.skipif(sys.platform == "win32", reason="POSIX server launcher")
def test_cli_traced_failure_exits_nonzero_with_server_stderr(tmp_path):
    result = run_adapter(tmp_path, "early-exit", "--server-trace")
    assert result.returncode != 0
    assert result.stdout == ""
    assert "closed stdout before response" in result.stderr
    assert "fixture discovery stderr" in result.stderr
