# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Following the broker's recovery plan literally recovers save readiness, once per surface (C12).

Each surface parses the plan it publishes to agents: the CLI's JSON `error.data.recovery_plan`
and MCP's rendered `recovery_plan` section. Not owned here: the plan matrix
(`broker.recovery-plan.*`); auto-refresh (`broker.save-import.auto-refresh`); the CLI's stderr
recovery hint (`cli.presentation.recovery-hints`), derived from the same projected error.
"""

import hashlib
import shlex
from dataclasses import dataclass

import pytest
from beam_test.json_wire import decode_json
from beam_test.mcp_scenarios import expect_result, modern_request, require_modern_result_envelope, workspace_arguments
from beam_test.mcp_text import extract_tool_text, parse_tool_text

pytestmark = pytest.mark.integration

FILES = {"W/A.lean": "def a : Nat := 1\n", "W/B.lean": "import W.A\ndef b : Nat := a\n"}


@dataclass(frozen=True)
class Success:
    version: int | None
    save_ready: bool | None


@dataclass(frozen=True)
class Failure:
    code: str
    message: str


@dataclass(frozen=True)
class StaleDependency(Failure):
    save_deps: tuple[str, ...]
    plan: tuple[tuple[str, str], ...]


def cli_action(step):
    words = shlex.split(step)
    assert len(words) == 3 and words[0] == "lean-beam" and words[1] in ("save", "refresh") and words[2], step
    return words[1], words[2]


def mcp_action(step):
    tool, _, payload = step.partition(" ")
    args = decode_json(payload.encode("utf-8"))
    assert isinstance(args, dict) and isinstance(args.get("path"), str) and args["path"], step
    if tool == "lean_save" and args.keys() == {"path"}:
        return "save", args["path"]
    if tool == "lean_sync" and args == {"path": args["path"], "refresh": True}:
        return "refresh", args["path"]
    raise AssertionError(f"unexpected MCP recovery action: {step!r}")


def cli_observation(response):
    if response["ok"]:
        result = response["result"]
        return Success(result.get("version"), result.get("readiness", {}).get("save_ready"))
    error = response["error"]
    if error["code"] != "syncBarrierIncomplete":
        return Failure(error["code"], error["message"])
    data = error["data"]
    plan = tuple(map(cli_action, data["recovery_plan"]))
    return StaleDependency(error["code"], error["message"], tuple(data["save_deps"]), plan)


def mcp_observation(result, name):
    require_modern_result_envelope(result, name)
    is_error = result.get("isError")
    assert type(is_error) is bool, result
    rendered = parse_tool_text(extract_tool_text(result, name, expected_error=is_error))
    if not is_error:
        return Success(rendered.version, rendered.flag("save_ready"))
    code, message = rendered.field("error"), rendered.field("message")
    assert code and message, rendered
    if code != "syncBarrierIncomplete":
        return Failure(code, message)
    deps, plan = rendered.section("save_deps"), rendered.section("recovery_plan")
    assert deps is not None and plan is not None, rendered
    return StaleDependency(code, message, tuple(deps.split("\n")), tuple(map(mcp_action, plan.split("\n"))))


def output(path):
    """Content, and the file identity a Lake rebuild replaces even when it writes the same bytes."""
    stat = path.stat()
    return hashlib.sha256(path.read_bytes()).hexdigest(), stat.st_ino, stat.st_mtime_ns


def follow_the_plan(project, call):
    """Make W/B's dependency stale, then run exactly the steps the plan names, in order."""
    for path in FILES:
        assert isinstance(call("sync", path), Success)
    project.write({"W/A.lean": "def a : Nat := 2\n"})
    assert isinstance(call("sync", "W/A.lean"), Success)
    stale = call("sync", "W/B.lean")
    assert isinstance(stale, StaleDependency), stale
    assert stale.save_deps == ("W/A.lean",), stale
    assert stale.plan == (("save", "W/A.lean"), ("refresh", "W/B.lean")), stale
    for phrase in ("stop if a step fails", "save readiness", "confirm cleanup"):
        assert phrase in stale.message, stale
    olean = project.root / ".lake/build/lib/lean/W/A.olean"
    before = output(olean)
    observations = []
    for operation, path in stale.plan:
        observations.append(call(operation, path))
        if operation == "save":
            saved = output(olean)
    *steps, last = observations
    assert all(isinstance(step, Success) for step in steps), steps
    assert isinstance(last, Success) and last.save_ready is True, last
    # Recovery used the save: it replaced W/A's output, and the refresh kept that file instead of
    # rebuilding W/A from source, which would recover just as well without any save.
    assert saved[0] != before[0], "the plan's save did not replace W/A's output"
    assert output(olean) == saved, "the refresh rebuilt W/A instead of using the save"


@pytest.fixture(scope="module")
def built_template(installed_runtime, tmp_path_factory, repo_selector):
    """One `lake build` shared by both recovery cases; cases copy it and never mutate it."""
    template = installed_runtime.project(tmp_path_factory.mktemp("recovery-template"), toolchain=repo_selector)
    template.project({"W.lean": "import W.B\n", **FILES})
    return template.root


@pytest.fixture
def project(installed_runtime, tmp_path, repo_selector, built_template):
    return installed_runtime.project(tmp_path, toolchain=repo_selector, template=built_template)


def test_following_the_cli_plan_recovers_save_readiness(project):
    """*Catches* a CLI plan whose steps, run as printed, leave the importer unready."""
    with project.owner():
        follow_the_plan(project, lambda operation, path: cli_observation(project.beam(operation, path)))


def test_following_the_mcp_plan_recovers_save_readiness(project, installed_runtime, tmp_path):
    """*Catches* an MCP plan whose tool calls, run as rendered, leave the importer unready."""
    with installed_runtime.mcp(cwd=tmp_path, timeout=90, label="recovery-plan") as client:

        def tool(name, arguments):
            params = {"name": name, "arguments": workspace_arguments(project.root, arguments)}
            return mcp_observation(expect_result(modern_request(client, "tools/call", params)), name)

        def call(operation, path):
            if operation == "refresh":
                return tool("lean_sync", {"path": path, "refresh": True})
            return tool("lean_" + operation, {"path": path})

        follow_the_plan(project, call)
        dropped = modern_request(
            client, "tools/call", {"name": "lean_drop_workspace", "arguments": workspace_arguments(project.root)}
        )
        assert extract_tool_text(expect_result(dropped), "workspace drop") == "dropped: true", dropped
        client.finish(timeout=90)
