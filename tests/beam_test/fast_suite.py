# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Fast suite selections and their checkout and installation prerequisites."""

from collections.abc import Callable

from .installation_fixture import stage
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
    "Beam.LSP:shared",
    "BeamPrivateSaveGate:shared",
)


def fast_steps(ctx) -> list[Step]:
    """Return Fast-only work; shared steps are composed by the CLI."""
    steps: list[Step] = []

    def add(name: str, action: Callable[[], None], *needs: str) -> None:
        steps.append(Step(name, action, needs=tuple(needs)))

    add("fast.build", lambda: ctx.build(*BUILD_TARGETS), "sdk.repo")
    add("lean.pure", lambda: ctx.lean_cases("pure"), "fast.build")
    add("lean.runtime", lambda: ctx.lean_cases("runtime"), "fast.build")
    # Live-stream and oversized-delivery observe real execution across the daemon socket.
    add("lean.loopback", lambda: ctx.lean_cases("loopback"), "fast.build", "loopback")
    add("lean.worker", lambda: ctx.lean_cases("worker"), "fast.build")

    def stage_installation() -> None:
        installation = ctx.work / "installation"
        stage(installation, repo=ctx.repo, admitted=(ctx.selector, ctx.sdk), build_env=ctx.env("construction"))

    add("fast.stage", stage_installation, "fast.build")

    # Component cases run checkout build products; cases needing TCP request the `loopback` fixture.
    # Reuse `fast.stage` when it succeeded; otherwise the tier stages its own, so a staging failure
    # does not block it. The runner always sets or clears the variable: a caller's value is never used.
    def component() -> None:
        installation = ctx.work / "installation"
        staged = installation if (installation / "manifest.json").is_file() else None
        overrides = {"BEAM_TEST_STAGED_CHECKOUT": staged}
        try:
            ctx.pytest("component", "-q", "--durations", "5", overrides=overrides)
        except BaseException:
            # Each failed case's tmp_path holds its evidence (save finalization keeps its gates there).
            ctx.retain()
            raise

    add("python.component", component, "fast.build")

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
    return steps
