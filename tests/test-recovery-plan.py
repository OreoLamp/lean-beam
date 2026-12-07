#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""Follow one broker-authored stale dependency recovery plan through installed CLI and MCP.

The recovery-plan matrix lives in `beam-fast-test --filter broker.recovery-plan`; this script owns
only how each surface renders and parses the plan."""

import argparse
import os
import shlex
import shutil
import tempfile
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import Literal

from beam_test.host_skips import require_loopback
from beam_test.installed_project import InstalledProject, load_target
from beam_test.json_wire import decode_json
from beam_test.mcp_scenarios import (
    expect_result,
    launch_mcp_client,
    modern_request,
    require_modern_result_envelope,
    workspace_arguments,
)
from beam_test.mcp_text import extract_tool_text, parse_tool_text
from beam_test.test_env import legacy_python_environment

REPO = Path(__file__).resolve().parent.parent
GOOD_FILES = {"W.lean": "import W.B\n", "W/A.lean": "def a : Nat := 1\n", "W/B.lean": "import W.A\ndef b : Nat := a\n"}


@dataclass(frozen=True)
class Action:
    operation: Literal["save", "refresh"]
    path: str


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
    plan: tuple[Action, ...]


def cli_action(step):
    words = shlex.split(step)
    assert len(words) == 3 and words[0] == "lean-beam", step
    operation, path = words[1:]
    assert operation in ("save", "refresh") and path, step
    return Action(operation, path)


def mcp_action(step):
    tool, _, payload = step.partition(" ")
    args = decode_json(payload.encode("utf-8"))
    assert isinstance(args, dict) and isinstance(args.get("path"), str) and args["path"], step
    if tool == "lean_save" and args.keys() == {"path"}:
        return Action("save", args["path"])
    if tool == "lean_sync" and args.keys() == {"path", "refresh"} and args["refresh"] is True:
        return Action("refresh", args["path"])
    raise AssertionError(f"unexpected MCP recovery action: {step!r}")


def cli_save_ready(sync):
    if "readiness" not in sync:
        return None
    ready = sync["readiness"]["save_ready"]
    assert type(ready) is bool, sync
    return ready


def cli_observation(response):
    if response["ok"]:
        result = response["result"]
        version = result.get("version")
        assert "version" not in result or (type(version) is int and version >= 0), result
        return Success(version, cli_save_ready(result))

    error = response["error"]
    data = error.get("data", {})
    code, message = error["code"], error["message"]
    assert isinstance(code, str) and isinstance(message, str), error
    if code == "syncBarrierIncomplete":
        deps, plan = data["save_deps"], data["recovery_plan"]
        assert isinstance(deps, list) and all(isinstance(dep, str) for dep in deps), data
        assert isinstance(plan, list) and all(isinstance(step, str) for step in plan), data
        return StaleDependency(code, message, tuple(deps), tuple(map(cli_action, plan)))
    return Failure(code, message)


def mcp_tool(client, root, name, args):
    response = modern_request(client, "tools/call", {"name": name, "arguments": workspace_arguments(root, args)})
    result = expect_result(response)
    assert isinstance(result, dict), response
    require_modern_result_envelope(result, name)
    is_error = result.get("isError")
    assert type(is_error) is bool, response
    return is_error, extract_tool_text(result, name, expected_error=is_error)


def mcp_observation(is_error, text):
    rendered = parse_tool_text(text)
    if not is_error:
        return Success(rendered.version, rendered.flag("save_ready"))

    code, message = rendered.field("error"), rendered.field("message")
    assert code and message, text
    if code == "syncBarrierIncomplete":
        deps, plan = rendered.section("save_deps"), rendered.section("recovery_plan")
        assert deps is not None and plan is not None, text
        return StaleDependency(code, message, tuple(deps.split("\n")), tuple(map(mcp_action, plan.split("\n"))))
    return Failure(code, message)


def establish_changed_dependency(case, call, surface):
    for path in ("W/A.lean", "W/B.lean"):
        synced = call("sync", path)
        assert isinstance(synced, Success), synced
    case.write({"W/A.lean": "def a : Nat := 2\n"})
    # CLI update submits the edit; MCP sync submits it and observes the new version together.
    update = call("update" if surface == "cli" else "sync", "W/A.lean")
    assert isinstance(update, Success) and update.version is not None, update
    if surface == "cli":
        synced = call("sync", "W/A.lean")
        assert isinstance(synced, Success), synced
    stale = call("sync", "W/B.lean")
    assert isinstance(stale, StaleDependency), stale
    assert stale.save_deps == ("W/A.lean",), stale
    assert stale.plan == (Action("save", "W/A.lean"), Action("refresh", "W/B.lean")), stale
    assert "stop if a step fails" in stale.message, stale
    assert "save readiness" in stale.message, stale
    assert "confirm cleanup" in stale.message, stale
    return stale


@contextmanager
def session(case, installation, surface):
    if surface == "cli":
        with case.owner():
            yield lambda operation, path: cli_observation(case.beam(operation, path))
        return

    client = launch_mcp_client([installation / "bin/lean-beam-mcp"], cwd=REPO, timeout=90, label="recovery-plan")

    def call(operation, path):
        if operation == "refresh":
            name, args = "lean_sync", {"path": path, "refresh": True}
        else:
            name, args = "lean_" + operation, {"path": path}
        return mcp_observation(*mcp_tool(client, case.root, name, args))

    with client:
        yield call
        is_error, dropped = mcp_tool(client, case.root, "lean_drop_workspace", {})
        assert is_error is False and dropped == "dropped: true", dropped
        client.finish(timeout=90)


def check_recovery(case, installation, surface):
    case.project(GOOD_FILES)
    with session(case, installation, surface) as call:
        stale = establish_changed_dependency(case, call, surface)
        saved, refreshed = (call(action.operation, action.path) for action in stale.plan)
        assert isinstance(saved, Success), saved
        assert isinstance(refreshed, Success) and refreshed.save_ready is True, refreshed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--installation", type=Path, default=os.environ.get("BEAM_TEST_INSTALLATION"))
    parser.add_argument("--toolchain", default=(REPO / "lean-toolchain").read_text().strip())
    args = parser.parse_args()
    installation, target = load_target(args.installation, args.toolchain, ["bin/lean-beam", "bin/lean-beam-mcp"])
    require_loopback()
    base = Path(tempfile.mkdtemp(prefix="beam-recovery-plan-")).resolve()
    try:
        for surface in ("cli", "mcp"):
            print(f"recovery plan: {surface}", flush=True)
            project = InstalledProject(base / surface, installation, installation / target["lean"], args.toolchain)
            check_recovery(project, installation, surface)
    finally:
        shutil.rmtree(base, ignore_errors=True)


if __name__ == "__main__":
    with legacy_python_environment("execution"):
        main()
