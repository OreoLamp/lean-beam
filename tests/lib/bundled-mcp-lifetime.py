#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""A bundled MCP workspace retains its generation and readmits before every Lean operation."""

import json
import sys
import tempfile
from contextlib import contextmanager
from functools import partial
from pathlib import Path

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from beam_test.cleanup import cleanup_on_exit
from beam_test.env import case_environment
from beam_test.legacy import legacy_python_environment
from beam_test.mcp import Client, expect_error, field, initialize, modern_request, tool_text
from beam_test.mcp import version as text_version


@contextmanager
def connect(server, project, env, modern, label):
    environment = case_environment(Path(tempfile.mkdtemp(prefix="environment-", dir=project.parent)), env)
    with Client([server], cwd=project, env=environment, timeout=30, label=label) as client:
        if modern:
            response = modern_request(client, "server/discover")
            assert "result" in response, response
        else:
            initialize(client)
        yield client


def tool(client, modern, name, arguments):
    request = partial(modern_request, client) if modern else client.request
    return request("tools/call", {"name": name, "arguments": arguments})


def sync(client, modern, project):
    return tool(client, modern, "lean_sync", {"path": "Main.lean", "workspace": {"root": str(project)}})


def flag(response, name):
    return field(tool_text(response["result"]), name)


def version(response):
    value = text_version(tool_text(response["result"]))
    assert value is not None, response
    return value


def project_at(root):
    root.mkdir()
    (root / "lakefile.toml").write_text('name = "runtime_generation"\n')
    (root / "Main.lean").write_text("def answer : Nat := 42\n")
    return root


def check(server, provenance, foreign_selector, *, env, matching_selectors=None):
    server, provenance = Path(server).resolve(), Path(provenance).resolve()
    original = provenance.read_bytes()
    with tempfile.TemporaryDirectory(prefix="beam-mcp-generation-") as directory:
        base = Path(directory).resolve()
        for modern in [False, True]:
            era = "modern" if modern else "legacy"
            for scenario in ["foreign selector", "unavailable selector", "generation"]:
                project = project_at(base / (era + "-" + scenario.replace(" ", "-")))
                healthy = project_at(base / (era + "-healthy-" + scenario.replace(" ", "-")))
                with (
                    connect(server, project, env, modern, era + ": " + scenario) as client,
                    cleanup_on_exit(partial((project / "lean-toolchain").unlink, missing_ok=True)),
                    cleanup_on_exit(partial(provenance.write_bytes, original)),
                ):
                    first_version = version(sync(client, modern, project))
                    (project / "Main.lean").write_text("def answer : Nat := 43\n")
                    retained_version = version(sync(client, modern, project))
                    assert retained_version > first_version
                    healthy_version = version(sync(client, modern, healthy))
                    if scenario == "generation":
                        record = json.loads(original)
                        replacement = "f" * 64 if record["payloadHash"] != "f" * 64 else "a" * 64
                        provenance.write_text(json.dumps(dict(record, payloadHash=replacement)))
                    else:
                        selector = foreign_selector if scenario == "foreign selector" else "beam-not-installed"
                        (project / "lean-toolchain").write_text(selector + "\n")
                    rejected = sync(client, modern, project)
                    message = expect_error(rejected, -32600)["message"]
                    if scenario == "generation":
                        assert "generation changed" in message and "restart" in message, rejected
                    elif scenario == "foreign selector":
                        assert "has no runtime for" in message, rejected
                        assert "bundled Beam serves only its containing Lean installation" in message, rejected
                        assert "lean-toolchain" in message and selector in message, rejected
                    else:
                        assert "unavailable locally" in message and "restore or link" in message, rejected
                        assert "retry" in message and "reinstall" not in message, rejected
                    if scenario == "generation":
                        identity = tool(client, modern, "beam_version", {})
                        message = expect_error(identity, -32603)["message"]
                        assert "Beam installation generation changed" in message, identity
                        assert "restart" in message, identity
                        dropped = tool(client, modern, "lean_drop_workspace", {"workspace": {"root": str(project)}})
                        assert flag(dropped, "dropped") == "true", dropped
                        recreated = sync(client, modern, project)
                        message = expect_error(recreated, -32600)["message"]
                        assert "generation changed" in message, recreated
                        provenance.write_bytes(original)
                        version(sync(client, modern, project))
                    else:
                        # Rejection of A does not replace it or interfere with initialized B.
                        actual_healthy_version = version(sync(client, modern, healthy))
                        assert actual_healthy_version == healthy_version
                        (project / "lean-toolchain").unlink()
                        actual_retained_version = version(sync(client, modern, project))
                        assert actual_retained_version == retained_version
                    provenance.write_text("{broken provenance")
                    request = partial(modern_request, client) if modern else client.request
                    tools = request("tools/list")
                    assert "result" in tools
                    dropped = tool(client, modern, "lean_drop_workspace", {"workspace": {"root": str(project)}})
                    assert flag(dropped, "dropped") == "true", dropped
                    client.finish(timeout=30)
            if matching_selectors:
                project = project_at(base / (era + "-aliases"))
                selector_file = project / "lean-toolchain"
                selector_file.write_text(matching_selectors[0] + "\n")
                with connect(server, project, env, modern, era + ": selector aliases") as client:
                    first = version(sync(client, modern, project))
                    (project / "Main.lean").write_text("def answer : Nat := 44\n")
                    retained = version(sync(client, modern, project))
                    assert retained > first
                    probed = tool(
                        client,
                        modern,
                        "lean_run_at",
                        {
                            "path": "Main.lean",
                            "version": retained,
                            "line": 2,
                            "character": 0,
                            "text": "#check answer",
                            "workspace": {"root": str(project)},
                        },
                    )
                    assert flag(probed, "success") == "true", probed
                    selector_file.write_text(matching_selectors[1] + "\n")
                    after_alias_change = version(sync(client, modern, project))
                    assert after_alias_change == retained
                    continued = tool(
                        client,
                        modern,
                        "lean_run_at",
                        {
                            "path": "Main.lean",
                            "version": retained,
                            "line": 2,
                            "character": 0,
                            "text": "#check answer",
                            "workspace": {"root": str(project)},
                        },
                    )
                    assert flag(continued, "success") == "true", continued
                    client.finish(timeout=30)
    print("bundled MCP legacy/modern admission, isolation, aliases, generation, and cleanup passed")


if __name__ == "__main__":
    with legacy_python_environment("execution"):
        # `env` holds per-case overrides. The scenario launcher applies the shared policy first.
        check(*sys.argv[1:], env={})
