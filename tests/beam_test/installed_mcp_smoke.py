# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check both MCP protocol families against one MCP executable through the shared stdio client.

Each family gets its own server: discovery or initialization, a workspace-bound `lean_sync` that
reaches a Lean worker, the missing-file and unsupported-source tool errors, and a clean exit after
stdin EOF. `tests/lib/installed-mcp-smoke.py` is the standalone entry point for the installer and
native toolchain suites; `test_installed_mcp.py` calls `protocol_families` directly.
"""

import os
import sys
import tempfile
from functools import partial
from pathlib import Path

from .mcp_protocol import MCP_MODERN_PROTOCOL_VERSION
from .mcp_scenarios import (
    expect_result,
    initialize,
    launch_mcp_client,
    modern_request,
    require,
    require_modern_result_envelope,
)
from .mcp_text import extract_tool_text, parse_tool_text

MISSING_SOURCE = "__beam_mcp_smoke_missing__.lean"


def check_discovery(discovery):
    require_modern_result_envelope(discovery, "server/discover")
    require(
        discovery.get("supportedVersions") == [MCP_MODERN_PROTOCOL_VERSION],
        f"unexpected discovery response: {discovery}",
    )


def check_sync(sync, *, modern):
    """Check a successful lean_sync result and summarize its progress header."""
    if modern:
        require_modern_result_envelope(sync, "lean_sync")
    output = parse_tool_text(extract_tool_text(sync, "lean_sync"))
    require(output.version is not None, f"lean_sync missing version payload: {sync}")
    updates = output.progress_updates()
    return {"done": True, "updates": 0} if updates is None else {"done": False, "updates": updates}


def check_source_error(failure, label, path, reason=None, *, modern):
    """Check a lean_sync tool error that rejects `path` as invalid parameters."""
    if modern:
        require_modern_result_envelope(failure, f"{label} lean_sync")
    error = parse_tool_text(extract_tool_text(failure, f"{label} error", expected_error=True))
    require(error.field("error") == "invalidParams", f"unexpected {label} error code: {failure}")
    message = error.field("message") or ""
    if reason is not None:
        require(reason in message, f"{label} error omitted reason {reason!r}: {failure}")
    require(path in message, f"{label} error omitted path {path!r}: {failure}")


def smoke(command, project_root, source, unsupported_sources, *, modern, server_trace):
    timeout = float(os.environ.get("BEAM_MCP_SMOKE_TIMEOUT", "60"))
    shutdown_timeout = float(os.environ.get("BEAM_MCP_SMOKE_SHUTDOWN_TIMEOUT", "30"))
    client = launch_mcp_client(
        command,
        cwd=project_root,
        timeout=timeout,
        label="installed-mcp-smoke",
        shutdown_timeout=min(shutdown_timeout, 5),
        server_trace=server_trace,
        diagnostics_watchdog_ms=os.environ.get("BEAM_MCP_STDIO_WAIT_DIAGNOSTICS_WATCHDOG_MS", "10000"),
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
            progress_summary = check_sync(sync(source), modern=modern)
            # Check the normal tool error path, rather than a separate CLI path preflight.
            require(not (project_root / MISSING_SOURCE).exists(), f"smoke fixture exists: {MISSING_SOURCE}")
            check_source_error(sync(MISSING_SOURCE), "missing-file", MISSING_SOURCE, modern=modern)
            for path, reason in unsupported_sources:
                check_source_error(sync(path), "unsupported-source", path, reason, modern=modern)
            client.finish(timeout=shutdown_timeout)
    except Exception:
        # close() has joined the stderr reader; traced failures still need its diagnostic tail.
        if client.server_trace and client.stderr_lines:
            print("\n".join(client.stderr_lines)[-65536:], file=sys.stderr)
        raise
    return progress_summary


def protocol_families(command, project_root, source, *, server_trace=False):
    """Run the smoke once per protocol family and return each family's sync progress summary.

    Unsupported inputs are created in a temporary directory under `project_root`, which must
    already contain `source`.
    """
    root = Path(project_root).resolve()
    with tempfile.TemporaryDirectory(prefix="beam-input-smoke-", dir=root) as scratch:
        inputs = Path(scratch)
        (inputs / "notes.txt").write_text("ordinary notes\n")
        (inputs / "Directory.lean").mkdir()
        unsupported = [
            (str((inputs / "notes.txt").relative_to(root)), "not a .lean source file"),
            (str((inputs / "Directory.lean").relative_to(root)), "not a regular source file"),
        ]
        return {
            family: smoke(command, root, source, unsupported, modern=modern, server_trace=server_trace)
            for family, modern in [("modern", True), ("legacy", False)]
        }
