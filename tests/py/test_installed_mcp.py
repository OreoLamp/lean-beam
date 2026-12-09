# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The installed MCP server works and reports its own installation (C14).

These are the MCP smoke checks of an installation. Not owned here: the tool set and discovery
text (`mcp.description-budget`, `Mcp/DiscoveryTest`); an unused runtime staying inactive at
startup (component `test_installation_entrypoints.py`); the reply checks themselves (unit
`test_installed_mcp_smoke.py`); MCP dispatch and the worker's plugin requests (`McpProtocolTest`,
`broker.lean.*`).

The plugin-backed `sync → todo → search` composition was deleted rather than moved: a corrupt
installed plugin makes `lean_sync` fail while the worker loads it, so the protocol-family sync
already shows that the installed server reaches a worker through the installed plugin.
"""

import re

import pytest
from beam_test.installed_mcp_smoke import protocol_families
from beam_test.json_wire import decode_json
from beam_test.mcp_scenarios import call_tool, initialize
from beam_test.project_version import read_project_version

pytestmark = pytest.mark.integration


@pytest.fixture
def selector(pytestconfig):
    return (pytestconfig.rootpath / "lean-toolchain").read_text(encoding="utf-8").strip()


def server(installation):
    return installation.root / "bin/lean-beam-mcp"


def test_beam_version_reports_the_installations_own_identity(installed_runtime, tmp_path, pytestconfig):
    manifest = decode_json((installed_runtime.root / "manifest.json").read_bytes())
    commit = manifest["sourceCommit"]
    assert re.fullmatch(r"[0-9a-f]{40}", commit), manifest
    assert re.fullmatch(r"[0-9a-f]{64}", manifest["payloadHash"]), manifest
    with installed_runtime.mcp(cwd=tmp_path, timeout=60, label="beam_version") as client:
        initialize(client)
        identity = call_tool(client, "beam_version")
        client.finish()
    expected = {
        "version": read_project_version(pytestconfig.rootpath),
        "wrapper": str(server(installed_runtime)),
        "server_binary": str(installed_runtime.root / manifest["components"]["frontends"]["mcp"]),
        "runtime_payload": manifest["payloadHash"],
        "source_commit": commit,
    }
    assert {name: identity.field(name) for name in expected} == expected, identity.text
    assert "source_branch" not in identity.fields and "source_dirty" not in identity.fields, identity.text


def test_both_protocol_families_sync_through_the_installed_plugin(installed_runtime, tmp_path, selector):
    project = installed_runtime.project(tmp_path, toolchain=selector)
    project.write(
        {
            "lean-toolchain": selector + "\n",
            "lakefile.toml": 'name = "smoke"\n',
            "Smoke.lean": "theorem smoke : 1 + 1 = 2 := rfl\n",
        }
    )
    progress = protocol_families([server(installed_runtime)], project.root, "Smoke.lean")
    assert progress.keys() == {"modern", "legacy"}, progress
