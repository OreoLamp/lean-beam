# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Fast suite selections and their checkout and installation prerequisites."""

import sys
from collections.abc import Callable

from .installation_fixture import prepare_project, stage
from .runner import Step

BUILD_TARGETS = (
    "beam-cli",
    "beam-cli-fixture",
    "beam-daemon",
    "beam-daemon-fixture",
    "beam-lake-helper-client-fixture",
    "lean-beam-mcp",
    "beam-fast-test",
    "beam-installation-construction-fixture",
    "beam-installation-stage-fixture",
)


def fast_steps(ctx) -> list[Step]:
    """Return Fast-only work; shared steps are composed by the CLI."""
    steps: list[Step] = []

    def add(name: str, action: Callable[[], None], *needs: str) -> None:
        steps.append(Step(name, action, needs=tuple(needs)))

    add("fast.build", lambda: ctx.build(*BUILD_TARGETS), "sdk.repo")
    add("fast.plugin", lambda: ctx.build("Beam.LSP:shared"), "sdk.repo")
    add("fast.save-gate", lambda: ctx.build("BeamPrivateSaveGate:shared"), "fast.plugin")
    add("lean.pure", lambda: ctx.lean_cases("pure"), "fast.build")
    add("lean.runtime", lambda: ctx.lean_cases("runtime"), "fast.build")
    # Live-stream and oversized-delivery observe real execution across the daemon socket.
    add("lean.loopback", lambda: ctx.lean_cases("loopback"), "fast.build", "loopback", "fast.plugin")
    add("lean.worker", lambda: ctx.lean_cases("worker"), "fast.build", "fast.plugin")

    # Component cases run checkout build products; cases needing TCP request the `loopback` fixture.
    def component() -> None:
        try:
            ctx.pytest("component", "-q", "--durations", "5")
        except BaseException:
            # Each failed case's tmp_path holds its evidence (save finalization keeps its gates there).
            ctx.retain()
            raise

    add("python.component", component, "fast.build", "fast.plugin", "fast.save-gate")

    def stage_installation() -> None:
        work = ctx.work
        installation = work / "installation"
        project = work / "project"
        stage(installation, repo=ctx.repo, admitted=(ctx.selector, ctx.sdk), build_env=ctx.env("construction"))
        prepare_project(project, ctx.sdk, repo=ctx.repo, build_env=ctx.env("construction"))

    add("fast.stage", stage_installation, "fast.build", "fast.plugin")

    # Integration cases run the staged installation's own processes; owners listen on loopback.
    def integration() -> None:
        try:
            ctx.pytest(
                "integration", "-q", "--durations", "5", overrides={"BEAM_TEST_INSTALLATION": ctx.work / "installation"}
            )
        except BaseException:
            ctx.retain()
            raise

    add("python.integration", integration, "fast.stage", "loopback")

    def run_python(script: str, *arguments: str, phase="execution", overrides=None, timeout=None, quiet=False) -> None:
        ctx.run(sys.executable, script, *arguments, phase=phase, overrides=overrides, timeout=timeout, quiet=quiet)

    # File and harness checks do not need Lean build products.
    add("fast.daemon-safety", lambda: ctx.run("bash", "scripts/check-daemon-safety.sh"))
    add("fast.task-priority", lambda: ctx.run("bash", "scripts/check-task-priority.sh"))

    # Staged installation consumers receive paths in their child environment only.
    def staged():
        work = ctx.work
        return {
            "BEAM_SESSION_ROOT": work / "sessions",
            "BEAM_TEST_INSTALLATION": work / "installation",
            "BEAM_TEST_PROJECT": work / "project",
        }

    def installed_contract(case, *args) -> None:
        ctx.run(sys.executable, "-m", "beam_test.installed_contracts", case, *args)

    add(
        "fast.lake-helper-lifetime",
        lambda: run_python("tests/test-lake-helper-lifetime.py", overrides=staged(), timeout=180, quiet=True),
        "fast.build",
        "fast.stage",
        "loopback",
    )

    add(
        "fast.installed-contracts",
        lambda: installed_contract("contracts", ctx.work / "installation", ctx.work / "project"),
        "fast.stage",
        "loopback",
    )

    def installed_mcp_smoke() -> None:
        ctx.run(
            sys.executable,
            "tests/lib/installed-mcp-smoke.py",
            ctx.work / "installation/bin/lean-beam-mcp",
            ctx.work / "project",
            overrides=staged(),
            timeout=float(ctx.source.get("BEAM_MCP_SMOKE_WATCHDOG_SECONDS") or "600"),
            quiet=True,
        )

    add("fast.installed-mcp-protocol-families", installed_mcp_smoke, "fast.stage", "loopback")
    return steps
