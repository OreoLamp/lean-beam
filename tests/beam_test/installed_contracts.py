# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Own Fast's installed launcher, feedback, and MCP workflow contracts."""

import argparse
import json
import os
import re
import subprocess
import tempfile
from functools import partial
from pathlib import Path

from lib.process_watchdog import run_with_watchdog

from .mcp_protocol import MCP_MODERN_PROTOCOL_VERSION
from .mcp_scenarios import (
    call_tool,
    expect_error_code,
    expect_result,
    initialize,
    launch_mcp_client,
    workspace_arguments,
)
from .project_version import read_project_version
from .test_env import prepare_execution_environment, prepare_legacy_python

_PROJECT_MARKERS = ("lean-toolchain", "lakefile.toml", "lakefile.lean")
_TOOLS = {
    "beam_version",
    "lean_drop_workspace",
    "lean_sync",
    "lean_run_at",
    "lean_goals",
    "lean_todo",
    "lean_search",
    "lean_hover",
    "lean_definition",
    "lean_references",
    "lean_save",
    "lean_close",
}
_SEARCH_HIT = re.compile(r"^theorem ([^ (]+)(?: \([^)]+\))?:$", re.MULTILINE)


def _require_cli_usage(result, message):
    assert result.returncode == 2 and message in result.stderr, result
    payload = json.loads(result.stdout)
    assert payload["ok"] is False and payload["error"]["code"] == "invalidParams", payload
    assert message in payload["error"]["message"], payload
    assert "result" not in payload, payload


def check_filesystem_root(installation, repo, env):
    # A fixture directory cannot expose an infinite parent traversal at the actual root.
    root = Path(repo.anchor)
    marked = any((root / marker).exists() for marker in _PROJECT_MARKERS)
    suffix = ".exe" if os.name == "nt" else ""
    cli = installation / "libexec" / f"beam-cli{suffix}"
    result = run_with_watchdog([cli, "status"], timeout=20, cwd=root, env=env)
    if marked:
        assert result.returncode == 0, result
        status = json.loads(result.stdout)
        assert status["ok"] is True and Path(status["result"]["workspace"]).samefile(root), status
    else:
        _require_cli_usage(result, "could not infer project root")
    print("Filesystem-root project discovery terminated with the expected result")


def _run(command, *args, cwd, env, input_text=None):
    if input_text is None:
        return run_with_watchdog([command, *args], timeout=30, cwd=cwd, env=env)
    return subprocess.run(
        [command, *args], input=input_text, capture_output=True, text=True, timeout=30, cwd=cwd, env=env, check=False
    )


def _stdout(result):
    assert result.returncode == 0, result
    return result.stdout


def _check_launcher_version(run, title, version, fields):
    output = _stdout(run("--version"))
    first, _, details = output.partition("\n")
    lines = details.splitlines()
    assert first == f"{title} {version}", output
    for label, expected in fields.items():
        assert [line for line in lines if line.startswith(f"{label}:")] == [f"{label}: {expected}"], output
    assert not any(line.startswith(("source branch:", "source dirty:")) for line in lines), output


def _check_cli_help(run):
    help_text = _stdout(run("--help"))
    assert "lean-beam [--pretty] [--root PATH] run-at" in help_text, help_text
    assert "lean-run-at" not in help_text and "reset-stats" not in help_text, help_text
    _require_cli_usage(run("feedback", "--help"), "unknown command 'feedback'")

    feedback_help = _stdout(run("feedback-report", "--help"))
    for phrase in (
        "does not upload or submit feedback",
        "input must be a JSON object",
        "title, summary, reproduction, expected, actual",
        "kind values: bug, ux, perf, docs, question",
        "severity values: low, medium, high, critical",
        "confidential",
        "request and response must be JSON objects",
        "retain narrative except for HOME-path redaction",
        "requested bundle paths remain in the local result",
    ):
        assert phrase in feedback_help, (phrase, feedback_help)


def _check_feedback(run, project, empty_root):
    ordinary = {
        "title": "CLI feedback fixture",
        "kind": "bug",
        "severity": "medium",
        "summary": "Smoke report.",
        "reproduction": "lean-beam feedback-report --stdin",
        "expected": "A report card is returned.",
        "actual": "A report card is returned.",
    }
    secret = "PRIVATE_CLI_CODE_57de"
    confidential = {**ordinary, "request": {"source": secret}, "confidential": True}

    def feedback(report, *args, root=project):
        return run("--root", root, "feedback-report", "--stdin", *args, input_text=json.dumps(report))

    for report, flags, message in (
        ({}, (), "missing required string field 'title'"),
        ({**ordinary, "confidental": True}, (), "feedback input accepts no undeclared fields: confidental"),
        (confidential, ("--no-redact",), "'confidential' cannot be combined with --no-redact"),
    ):
        _require_cli_usage(feedback(report, *flags), message)

    public = json.loads(_stdout(feedback(ordinary)))
    assert public["metadata"]["kind"] == "bug" and public["metadata"]["severity"] == "medium", public
    assert isinstance(public["collected"]["daemon"], dict), public
    for phrase in (
        "CLI feedback fixture",
        "Review before posting publicly",
        "Beam does not submit feedback automatically",
    ):
        assert phrase in public["markdown"], (phrase, public)

    for root in (project, empty_root):
        text = _stdout(feedback(confidential, root=root))
        private = json.loads(text)
        assert private["metadata"]["confidential"] is True and private["metadata"]["active_root"] is None, private
        assert private["collection_warnings"] == [], private
        assert "do not post this report publicly" in private["markdown"], private
        assert "openFiles" not in private["collected"] and "daemon" not in private["collected"], private
        assert secret not in text and str(root) not in text, private


def _check_mcp_workflow(server, repo, installation, project, commit, version):
    request_timeout = float(os.environ.get("BEAM_MCP_SMOKE_REQUEST_TIMEOUT", "60"))
    shutdown_timeout = float(os.environ.get("BEAM_MCP_SMOKE_SHUTDOWN_TIMEOUT", "30"))
    with launch_mcp_client(
        [server], cwd=repo, timeout=request_timeout, shutdown_timeout=shutdown_timeout, label="fast MCP workflow"
    ) as client:
        initialize(client)
        tools = expect_result(client.request("tools/list"))["tools"]
        assert isinstance(tools, list), tools
        assert len(tools) == len(_TOOLS) and {tool["name"] for tool in tools} == _TOOLS, tools

        identity = call_tool(client, "beam_version", {})
        assert identity.field("wrapper") == str(server), identity.text
        assert identity.field("server_binary") == str(installation / "libexec/lean-beam-mcp"), identity.text
        assert identity.field("source_commit") == commit and identity.field("version") == version, identity.text
        assert "source_branch" not in identity.fields and "source_dirty" not in identity.fields, identity.text
        assert identity.flag("runtime_active") is False, identity.text

        path = "TodoSmoke.lean"
        synced = call_tool(client, "lean_sync", workspace_arguments(project, {"path": path}))
        assert synced.version is not None, synced.text
        todo = call_tool(
            client,
            "lean_todo",
            workspace_arguments(
                project,
                {
                    "path": path,
                    "version": synced.version,
                    "start_line": 14,
                    "start_character": 0,
                    "end_line": 15,
                    "end_character": 0,
                    "kinds": ["sorry"],
                },
            ),
        )
        sorries = todo.section("sorries")
        assert todo.natural("items") == 1 and sorries is not None, todo.text
        # A run_at position equal to the range start is implicit.
        assert "14:2-14:7:" in sorries.splitlines() and "(run_at" not in sorries, todo.text

        search = call_tool(
            client, "lean_search", workspace_arguments(project, {"path": path, "query": "Nat.add_comm", "limit": 5})
        )
        hits = search.section("hits")
        assert hits is not None and "Nat.add_comm" in _SEARCH_HIT.findall(hits), search.text
        expect_error_code(client.request("tools/call", {"name": "$/lean/runAt", "arguments": {}}), -32602)
        client.finish()


def check_installed_contracts(installation, project, repo, scratch, env):
    version = read_project_version(repo)
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, env=env, text=True, timeout=10).strip()
    cli = installation / "bin/lean-beam"
    server = installation / "bin/lean-beam-mcp"
    cli_binary = installation / "libexec/beam-cli"
    manifest = json.loads((installation / "manifest.json").read_text(encoding="utf-8"))
    payload = manifest["payloadHash"]
    assert re.fullmatch(r"[a-f0-9]{64}", payload), manifest
    cli_run = partial(_run, cli, cwd=repo, env=env)
    mcp_run = partial(_run, server, cwd=repo, env=env)
    _check_launcher_version(
        cli_run,
        "lean-beam",
        version,
        {"wrapper": cli, "beam cli": cli_binary, "runtime payload": payload, "source commit": commit},
    )
    _check_launcher_version(
        mcp_run,
        "lean-beam-mcp",
        version,
        {
            "wrapper": server,
            "server binary": installation / "libexec/lean-beam-mcp",
            "mcp protocol": MCP_MODERN_PROTOCOL_VERSION,
            "source commit": commit,
        },
    )
    _check_cli_help(cli_run)
    empty_root = scratch / "non-project"
    empty_root.mkdir()
    _check_feedback(cli_run, project, empty_root)
    _require_cli_usage(cli_run("--root", empty_root, "serve"), "workspace root is not a Lean/Lake project")
    removed_root = mcp_run("--root", project)
    assert removed_root.returncode == 1 and not removed_root.stdout, removed_root
    assert "unexpected lean-beam-mcp argument '--root'" in removed_root.stderr, removed_root
    _check_mcp_workflow(server, repo, installation, project, commit, version)


def main():
    prepare_legacy_python()
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="case", required=True)
    commands.add_parser("root-discovery").add_argument("installation", type=Path)
    contracts = commands.add_parser("contracts")
    contracts.add_argument("installation", type=Path)
    contracts.add_argument("project", type=Path)
    args = parser.parse_args()
    repo = Path(__file__).resolve().parents[2]
    installation = args.installation.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="beam-installed-contracts-") as directory:
        scratch = Path(directory).resolve()
        env = prepare_execution_environment(scratch)
        if args.case == "root-discovery":
            check_filesystem_root(installation, repo, env)
        else:
            check_installed_contracts(installation, args.project.resolve(strict=True), repo, scratch, env)


if __name__ == "__main__":
    main()
