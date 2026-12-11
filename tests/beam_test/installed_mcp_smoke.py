# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check both MCP protocol families against one MCP executable.

Each family gets its own server: discovery or initialization, a workspace-bound `lean_sync` that
reaches a Lean worker, the missing-file and unsupported-source tool errors, and a clean exit after
stdin EOF. The reply envelopes themselves are owned by `mcp.dispatch.*`. `tests/lib/installed-mcp-smoke.py`
is the standalone entry point for the installer and native toolchain suites; `test_installed_mcp.py`
calls `protocol_families` directly.
"""

import sys
import tempfile
from functools import partial
from pathlib import Path

from .env import case_environment
from .mcp import MODERN_PROTOCOL_VERSION, Client, expect_result, field, initialize, modern_request, tool_text, version

MISSING_SOURCE = "__beam_mcp_smoke_missing__.lean"


def check_discovery(discovery):
    assert discovery.get("supportedVersions") == [MODERN_PROTOCOL_VERSION], discovery


def check_sync(sync):
    """The synced document version of a successful `lean_sync` result."""
    text = tool_text(sync)
    assert version(text) is not None, f"lean_sync missing its version line: {text!r}"
    return version(text)


def check_source_error(failure, label, path, reason=None):
    """Check a `lean_sync` tool error that rejects `path` as invalid parameters."""
    text = tool_text(failure, error=True)
    assert field(text, "error") == "invalidParams", f"unexpected {label} error code: {text!r}"
    message = field(text, "message") or ""
    assert reason is None or reason in message, f"{label} error omitted reason {reason!r}: {text!r}"
    assert path in message, f"{label} error omitted path {path!r}: {text!r}"


def smoke(command, project_root, source, unsupported_sources, *, modern, server_trace, timeout, env):
    client = Client(
        command, cwd=project_root, env=env, timeout=timeout, label="installed-mcp-smoke", allow_stderr=server_trace
    )
    try:
        with client:
            request = partial(modern_request, client) if modern else client.request

            def sync(path):
                arguments = {"path": path, "workspace": {"root": str(project_root)}}
                return expect_result(request("tools/call", {"name": "lean_sync", "arguments": arguments}))

            if modern:
                check_discovery(expect_result(request("server/discover")))
            else:
                initialize(client)
            synced = check_sync(sync(source))
            # Check the normal tool error path, rather than a separate CLI path preflight.
            assert not (project_root / MISSING_SOURCE).exists(), f"smoke fixture exists: {MISSING_SOURCE}"
            check_source_error(sync(MISSING_SOURCE), "missing-file", MISSING_SOURCE)
            for path, reason in unsupported_sources:
                check_source_error(sync(path), "unsupported-source", path, reason)
            client.finish(timeout=30)
    except Exception:
        if server_trace:
            print(client.stderr[-65536:], file=sys.stderr)
        raise
    return synced


def protocol_families(command, project_root, source, *, server_trace=False, timeout=60):
    """Run the smoke once per protocol family and return each family's synced document version.

    `timeout` bounds each request in seconds. Unsupported inputs and the server's child environment
    are created in a temporary directory under `project_root`, which must already contain `source`.
    """
    root = Path(project_root).resolve()
    with tempfile.TemporaryDirectory(prefix="beam-input-smoke-", dir=root) as scratch:
        inputs = Path(scratch)
        (inputs / "notes.txt").write_text("ordinary notes\n", encoding="utf-8", newline="")
        (inputs / "Directory.lean").mkdir()
        unsupported = [
            (str((inputs / "notes.txt").relative_to(root)), "not a .lean source file"),
            (str((inputs / "Directory.lean").relative_to(root)), "not a regular source file"),
        ]
        trace = {"LEAN_BEAM_MCP_TRACE": "1", "LEAN_BEAM_BROKER_TRACE": "1"} if server_trace else {}
        return {
            family: smoke(
                command,
                root,
                source,
                unsupported,
                modern=modern,
                server_trace=server_trace,
                timeout=timeout,
                env=case_environment(inputs / f"environment-{family}", trace),
            )
            for family, modern in [("modern", True), ("legacy", False)]
        }
