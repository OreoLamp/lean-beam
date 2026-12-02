#!/usr/bin/env python3

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Exercise an installed MCP executable through the shared external stdio client."""

import argparse
import json
import os
import sys
import tempfile
from functools import partial
from pathlib import Path


if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from beam_test import mcp_text
from beam_test.mcp_protocol import MCP_MODERN_PROTOCOL_VERSION
from beam_test.mcp_scenarios import (
    launch_mcp_client,
    expect_result,
    initialize,
    modern_request,
    require,
    require_modern_result_envelope,
)
from beam_test.test_env import prepare_legacy_python


def smoke(server, project_root, source, unsupported_sources, *, modern, server_trace):
    timeout = float(os.environ.get("BEAM_MCP_SMOKE_TIMEOUT", "60"))
    shutdown_timeout = float(os.environ.get("BEAM_MCP_SMOKE_SHUTDOWN_TIMEOUT", "30"))
    client = launch_mcp_client(
        [server], cwd=project_root, timeout=timeout, label="installed-mcp-smoke",
        shutdown_timeout=min(shutdown_timeout, 5), server_trace=server_trace,
        diagnostics_watchdog_ms=os.environ.get("BEAM_MCP_STDIO_WAIT_DIAGNOSTICS_WATCHDOG_MS", "10000"),
    )
    try:
        with client:
            request = partial(modern_request, client) if modern else client.request
            if modern:
                discovery = expect_result(request("server/discover"))
                require_modern_result_envelope(discovery, "server/discover")
                require(
                    discovery.get("supportedVersions") == [MCP_MODERN_PROTOCOL_VERSION],
                    f"unexpected discovery response: {discovery}",
                )
            else:
                initialize(client)
            sync = expect_result(request("tools/call", {
                "name": "lean_sync",
                "arguments": {"path": source, "workspace": {"root": str(project_root)}},
            }))
            if modern:
                require_modern_result_envelope(sync, "lean_sync")
            sync_text = mcp_text.extract_tool_text(sync, "lean_sync")
            headers = mcp_text.parse_headers(sync_text)
            require(isinstance(headers.get("version"), int),
                          f"lean_sync missing version payload: {sync}")
            progress_val = headers.get("progress")
            if progress_val is not None:
                require(
                    isinstance(progress_val, str) and progress_val.startswith("incomplete (updates="),
                    f"invalid document_progress header: {sync}",
                )
                updates_str = progress_val.split("updates=", 1)[1].split(",", 1)[0].split(")", 1)[0]
                require(updates_str.isdigit(), f"invalid document_progress header: {sync}")
                progress_summary = {"done": False, "updates": int(updates_str)}
            else:
                progress_summary = {"done": True, "updates": 0}

            # Check the normal tool error path, rather than a separate CLI path preflight.
            missing = "__beam_mcp_smoke_missing__.lean"
            require(not (project_root / missing).exists(), f"smoke fixture exists: {missing}")
            failure = expect_result(request("tools/call", {
                "name": "lean_sync",
                "arguments": {"path": missing, "workspace": {"root": str(project_root)}},
            }))
            if modern:
                require_modern_result_envelope(failure, "missing-file lean_sync")
            error = mcp_text.parse_headers(
                mcp_text.extract_tool_text(failure, "missing-file error", expected_error=True)
            )
            require(error.get("error") == "invalidParams", f"unexpected missing-file error code: {failure}")
            require(missing in str(error.get("message", "")), f"missing-file error omitted path: {failure}")
            for path, reason in unsupported_sources:
                failure = expect_result(request("tools/call", {
                    "name": "lean_sync",
                    "arguments": {"path": path, "workspace": {"root": str(project_root)}},
                }))
                if modern:
                    require_modern_result_envelope(failure, "unsupported-source lean_sync")
                error = mcp_text.parse_headers(
                    mcp_text.extract_tool_text(
                        failure, "unsupported-source error", expected_error=True
                    )
                )
                require(error.get("error") == "invalidParams",
                              f"unexpected unsupported-source error code: {failure}")
                message = error.get("message")
                require(isinstance(message, str) and reason in message,
                        f"unsupported-source error omitted reason {reason!r}: {failure}")
                require(path in message, f"unsupported-source error omitted path {path!r}: {failure}")
            client.finish(timeout=shutdown_timeout)
    except Exception:
        # close() has joined the stderr reader; traced failures still need its diagnostic tail.
        if client.server_trace and client.stderr_lines:
            print("\n".join(client.stderr_lines)[-65536:], file=sys.stderr)
        raise
    return progress_summary


def main():
    prepare_legacy_python()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server")
    parser.add_argument("project_root", type=Path)
    parser.add_argument("source", nargs="?", default="PositionEmptyLine.lean")
    parser.add_argument("--server-trace", action="store_true")
    args = parser.parse_args()
    root = args.project_root.resolve()
    with tempfile.TemporaryDirectory(prefix="beam-input-smoke-", dir=root) as scratch:
        inputs = Path(scratch)
        (inputs / "notes.txt").write_text("ordinary notes\n")
        (inputs / "Directory.lean").mkdir()
        unsupported = [
            (str((inputs / "notes.txt").relative_to(root)), "not a .lean source file"),
            (str((inputs / "Directory.lean").relative_to(root)), "not a regular source file"),
        ]
        progress = {
            family: smoke(args.server, root, args.source, unsupported,
                          modern=modern, server_trace=args.server_trace)
            for family, modern in [("modern", True), ("legacy", False)]
        }
    print(json.dumps({"ok": True, "progress": progress}, sort_keys=True))


if __name__ == "__main__":
    main()
