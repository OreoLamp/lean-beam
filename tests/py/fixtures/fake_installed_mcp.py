# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Minimal stdio MCP server for the installed smoke adapter's process-boundary cases.

Usage: fake_installed_mcp.py MODE, where MODE is `success`, `missing-accepted`, or `early-exit`.
"""

import json
import os
import sys
import threading
import time

# Fallback after a failed case, never evidence that the client reaped this process.
threading.Thread(target=lambda: (time.sleep(30), os._exit(124)), daemon=True).start()

mode = sys.argv[1]
if mode == "early-exit":
    sys.stdin.readline()
    print("fixture discovery stderr", file=sys.stderr, flush=True)
    sys.exit(0)

ENVELOPE = {"resultType": "complete", "_meta": {"io.modelcontextprotocol/serverInfo": {"name": "lean-beam-mcp"}}}
REASONS = {"notes.txt": "not a .lean source file", "Directory.lean": "not a regular source file"}


def reply(request, result):
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)


def tool_text(text, *, error):
    return {"isError": error, "content": [{"type": "text", "text": text}], **ENVELOPE}


for line in sys.stdin:
    request = json.loads(line)
    method = request.get("method")
    if method == "server/discover":
        reply(request, {"supportedVersions": ["2026-07-28"], **ENVELOPE})
    elif method == "initialize":
        reply(request, {"protocolVersion": "2025-11-25", "capabilities": {"tools": {}, "logging": {}}})
    elif method == "tools/call":
        path = request["params"]["arguments"]["path"]
        name = os.path.basename(path)
        if name == "__beam_mcp_smoke_missing__.lean":
            text = f"error: invalidParams\nmessage: missing {path}"
            reply(request, tool_text(text, error=mode != "missing-accepted"))
        elif name in REASONS:
            reply(request, tool_text(f"error: invalidParams\nmessage: {path} is {REASONS[name]}", error=True))
        else:
            notice = {"level": "notice", "logger": "beam.status", "data": {"message": "lean_sync is still working."}}
            print(json.dumps({"jsonrpc": "2.0", "method": "notifications/message", "params": notice}), flush=True)
            reply(request, tool_text("v1\nsave_ready: true", error=False))
