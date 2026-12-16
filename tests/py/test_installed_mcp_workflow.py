# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""An agent's proof workflow through the installed MCP server, and what only one server process
serving several workspaces shows: concurrent first use, and workspaces on two toolchains.

Each tool's own contract is owned in process (`mcp.dispatch.*`, `mcp.render.*`, `broker.lean.*`);
these cases check that the installed pieces compose: the server reaches each workspace's Lean
through the installed plugin and Lake helper, answers an edit loop in order, and keeps workspaces
and their runtimes apart.
"""

import os
from pathlib import Path

import pytest
from beam_test.mcp import call_tool, field, initialize, on_workspace, section, version
from beam_test.polling import wait_until

PROOF = "theorem goal_smoke : True := by\n  trivial\n"
# A command position: the empty last line.
MAIN = "def answer : Nat := 42\n\n"


def lean_lib(name, *, server_args=()):
    args = f"moreGlobalServerArgs = {list(server_args)!r}\n".replace("'", '"') if server_args else ""
    return f'name = "{name.lower()}"\ndefaultTargets = ["{name}"]\n{args}[[lean_lib]]\nname = "{name}"\n'


def test_proof_workflow(installed_runtime, tmp_path, repo_selector):
    """*Catches* an installed server that cannot carry an agent through sync, goals, probes, an edit,
    a stale-version refusal, search and save in one session."""
    project = installed_runtime.project(tmp_path / "proof", toolchain=repo_selector)
    project.project({"Proof.lean": PROOF}, lakefile=lean_lib("Proof"))
    root, path = project.root, {"path": "Proof.lean"}
    at_trivial = {**path, "line": 2, "character": 2}
    with installed_runtime.mcp(cwd=tmp_path, timeout=120, label="proof workflow") as client:
        initialize(client)
        synced = call_tool(client, "lean_sync", on_workspace(root, path))
        first = version(synced)
        assert first is not None and field(synced, "save_ready") == "true", synced

        before = call_tool(client, "lean_goals", on_workspace(root, {**at_trivial, "version": first, "mode": "before"}))
        assert "⊢ True" in (section(before, "goals") or ""), before
        after = call_tool(client, "lean_goals", on_workspace(root, {**at_trivial, "version": first, "mode": "after"}))
        assert field(after, "goals") == "0" and section(after, "goals") is None, after

        def probe(text, version_):
            return call_tool(
                client, "lean_run_at", on_workspace(root, {**at_trivial, "version": version_, "text": text})
            )

        solved = probe("exact trivial", first)
        assert field(solved, "success") == "true" and field(solved, "next_handle") is None, solved
        refuted = probe("exact (0 : Nat)", first)
        assert field(refuted, "success") == "false" and field(refuted, "next_handle") is None, refuted

        (root / "Proof.lean").write_text(PROOF + "\ntheorem also : 1 + 1 = 2 := rfl\n", encoding="utf-8")
        edited = version(call_tool(client, "lean_sync", on_workspace(root, path)))
        assert edited is not None and edited > first, edited
        stale = call_tool(
            client,
            "lean_run_at",
            on_workspace(root, {**at_trivial, "version": first, "text": "exact trivial"}),
            error=True,
        )
        assert field(stale, "error") == "contentModified", stale

        search = call_tool(client, "lean_search", on_workspace(root, {**path, "query": "Nat.add_comm", "limit": 5}))
        assert "Nat.add_comm" in (section(search, "hits") or ""), search
        saved = call_tool(client, "lean_save", on_workspace(root, path))
        assert field(saved, "module") == "Proof" and (root / field(saved, "trace")).is_file(), saved
        assert call_tool(client, "lean_close", on_workspace(root, path)).strip(), "lean_close returned no text"
        client.finish(timeout=60)


def test_concurrent_first_use_across_files_and_workspaces(installed_runtime, tmp_path, repo_selector):
    """*Catches* a cold start that serializes into a failure, a request answered from another file
    or workspace, or a drop that disturbs the other workspace's open documents."""

    def source(answer):
        return f'def answer : String := "{answer}"\n\n'

    files = {"a": {"Main.lean": "a-main", "Other.lean": "a-other"}, "b": {"Main.lean": "b-main"}}
    roots = {}
    for name, answers in files.items():
        project = installed_runtime.project(tmp_path / name, toolchain=repo_selector)
        project.project({path: source(answer) for path, answer in answers.items()}, lakefile=lean_lib("Main"))
        roots[name] = project.root
    calls = [(name, path) for name, answers in files.items() for path in answers]
    with installed_runtime.mcp(cwd=tmp_path, timeout=180, label="concurrent first use") as client:
        initialize(client)

        def answer(name, path, version_):
            at_end = {"path": path, "version": version_, "line": 2, "character": 0, "text": "#eval answer"}
            return section(call_tool(client, "lean_run_at", on_workspace(roots[name], at_end)), "messages") or ""

        sent = [
            client.send_request(
                "tools/call", {"name": "lean_sync", "arguments": on_workspace(roots[name], {"path": path})}
            )
            for name, path in calls
        ]
        for request in reversed(sent):
            response = client.read_response(request)
            assert version(response["result"]["content"][0]["text"]) == 1, response
        for name, path in calls:
            assert f'"{files[name][path]}"' in answer(name, path, 1), (name, path)
        # Edited before the drop and not yet synced: only B's surviving document syncs to version 2.
        (roots["b"] / "Main.lean").write_text(source("b-edited"), encoding="utf-8")
        drop = {"workspace": on_workspace(roots["a"])["workspace"]}
        assert field(call_tool(client, "lean_drop_workspace", drop), "dropped") == "true"
        assert field(call_tool(client, "lean_drop_workspace", drop), "dropped") == "false"
        assert version(call_tool(client, "lean_sync", on_workspace(roots["b"], {"path": "Main.lean"}))) == 2
        assert '"b-edited"' in answer("b", "Main.lean", 2)
        client.finish(timeout=60)


@pytest.mark.on("linux")
def test_dropping_a_workspace_releases_its_pipes(installed_runtime, tmp_path, repo_selector):
    """*Catches* a drop that leaves the server holding the dropped runtime's pipes, which an agent's
    long session would accumulate one set per drop."""
    project = installed_runtime.project(tmp_path / "pipes", toolchain=repo_selector)
    project.project({"Main.lean": MAIN}, lakefile=lean_lib("Main"))
    with installed_runtime.mcp(cwd=tmp_path, timeout=120, label="drop releases pipes") as client:

        def pipes():
            fds = Path(f"/proc/{client.proc.pid}/fd")
            return {target for entry in fds.iterdir() if (target := _link(entry)).startswith("pipe:")}

        initialize(client)
        before = pipes()
        for cycle in range(3):
            synced = version(call_tool(client, "lean_sync", on_workspace(project.root, {"path": "Main.lean"})))
            assert synced is not None and pipes() - before, f"cycle {cycle}: the runtime opened no pipes"
            drop = {"workspace": on_workspace(project.root)["workspace"]}
            assert field(call_tool(client, "lean_drop_workspace", drop), "dropped") == "true", cycle
            wait_until(
                lambda: pipes() <= before,
                f"cycle {cycle}: the dropped runtime's pipes closed",
                timeout=10,
                evidence=lambda: pipes() - before,
            )
        client.finish(timeout=60)


def _link(entry):
    try:
        return os.readlink(entry)
    except FileNotFoundError:
        return ""


def test_workspaces_on_two_toolchains_share_one_server(toolchains, tmp_path, repo_selector):
    """*Catches* one server process that reuses a runtime across toolchains, drops a workspace's
    Lake server arguments, or saves through the other toolchain's Lake."""
    selectors = [repo_selector, next(s for s in toolchains.lean_by_toolchain if s != repo_selector)]
    roots = []
    for selector in selectors:
        project = toolchains.project(tmp_path / selector.rsplit(":", 1)[-1], toolchain=selector)
        project.project({"Main.lean": MAIN}, lakefile=lean_lib("Main", server_args=["-Dpp.universes=true"]))
        roots.append(project.root)
    with toolchains.mcp(cwd=tmp_path, timeout=180, label="two toolchains") as client:
        initialize(client)
        sent = [
            client.send_request(
                "tools/call", {"name": "lean_sync", "arguments": on_workspace(root, {"path": "Main.lean"})}
            )
            for root in roots
        ]
        for request in reversed(sent):
            assert version(client.read_response(request)["result"]["content"][0]["text"]) == 1
        for root, selector in zip(roots, selectors, strict=True):
            at_end = on_workspace(root, {"path": "Main.lean", "version": 1, "line": 2, "character": 0})
            running = call_tool(client, "lean_run_at", {**at_end, "text": "#eval Lean.versionString"})
            assert selector.rsplit(":v", 1)[-1] in (section(running, "messages") or ""), (selector, running)
            universes = call_tool(client, "lean_run_at", {**at_end, "text": "#check @id"})
            assert "id.{" in (section(universes, "messages") or ""), (selector, universes)
            saved = call_tool(client, "lean_save", on_workspace(root, {"path": "Main.lean"}))
            assert field(saved, "module") == "Main" and (root / field(saved, "trace")).is_file(), (selector, saved)
        client.finish(timeout=60)
