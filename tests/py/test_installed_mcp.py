# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The installed MCP server reports its own installation (C14).

Not owned here: the tool set and discovery text (`mcp.description-budget`, `Mcp/DiscoveryTest`);
an unused runtime staying inactive at startup (component `test_installation_entrypoints.py`); the
installed server reaching a worker through the installed plugin (`test_installed_mcp_workflow.py`);
the protocol families and dispatch (`mcp.dispatch.*`, `mcp.framing.*`); the worker's plugin
requests (`broker.lean.*`).
"""

from beam_test import REPO_ROOT
from beam_test.mcp import call_tool, field, initialize
from beam_test.project_version import read_project_version
from beam_test.sdk import exe


def server(installation):
    return installation.root / f"bin/{exe('lean-beam-mcp')}"


def test_beam_version_reports_the_installations_own_identity(installed_runtime, tmp_path):
    manifest = installed_runtime.read_staged_identity()
    with installed_runtime.mcp(cwd=tmp_path, timeout=60, label="beam_version") as client:
        initialize(client)
        identity = call_tool(client, "beam_version")
        client.finish()
    expected = {
        "version": read_project_version(REPO_ROOT),
        "wrapper": str(server(installed_runtime)),
        "server_binary": str(installed_runtime.root / manifest["components"]["frontends"]["mcp"]),
        "runtime_payload": manifest["payloadHash"],
        "source_commit": manifest["sourceCommit"],
    }
    assert {name: field(identity, name) for name in expected} == expected, identity
    assert field(identity, "source_branch") is None and field(identity, "source_dirty") is None, identity
