# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Fast suite steps, retaining the legacy runner's leaf inventory."""

import sys
from collections.abc import Callable

from .installation_fixture import prepare_project, stage
from .runner import Step

BUILD_TARGETS = (
    "Beam.LSP:shared",
    "BeamPrivateSaveGate:shared",
    "beam-cli",
    "beam-daemon",
    "beam-daemon-fixture",
    "beam-lake-helper-client-fixture",
    "lean-beam-mcp",
    "beam-system-contract-test",
    "beam-transaction-test",
    "beam-prune-lock-test",
    "beam-fast-test",
    "beam-backend-process-test",
    "beam-transport-test",
    "beam-broker-protocol-test",
    "beam-broker-pending-test",
    "beam-broker-document-state-test",
    "beam-closing-model-test",
    "beam-publication-test",
    "beam-broker-open-docs-test",
    "beam-daemon-smoke-test",
    "beam-sync-concurrency-test",
    "beam-daemon-save-stream-test",
    "beam-daemon-stream-contract-test",
    "beam-sync-result-test",
    "beam-daemon-backend-startup-test",
    "beam-cli-daemon-test",
    "beam-feedback-test",
    "beam-mcp-render-test",
    "beam-mcp-projection-test",
    "beam-installation-construction-test",
    "beam-installation-manifest-test",
    "beam-installation-lookup-test",
    "beam-installation-stage-fixture",
    "beam-mcp-protocol-test",
)


def fast_steps(ctx) -> list[Step]:
    """Return Fast-only work; shared steps are composed by the CLI."""
    steps: list[Step] = []

    def add(name: str, action: Callable[[], None], *needs: str) -> None:
        steps.append(Step(name, action, needs=tuple(needs)))

    add("fast.build", lambda: ctx.build(*BUILD_TARGETS), "sdk.repo")
    add("lean.pure", lambda: ctx.lean_cases("pure"), "fast.build")
    add("lean.runtime", lambda: ctx.lean_cases("runtime"), "fast.build")

    def stage_installation() -> None:
        work = ctx.work
        installation = work / "installation"
        project = work / "project"
        stage(installation, repo=ctx.repo, admitted=(ctx.selector, ctx.sdk), build_env=ctx.env("construction"))
        prepare_project(project, ctx.sdk, repo=ctx.repo, build_env=ctx.env("construction"))

    add("fast.stage", stage_installation, "fast.build")

    def run_python(script: str, *arguments: str, phase="execution", overrides=None, timeout=None, quiet=False) -> None:
        ctx.run(sys.executable, script, *arguments, phase=phase, overrides=overrides, timeout=timeout, quiet=quiet)

    def run_binary(name: str, *, timeout=None, quiet=True) -> None:
        suffix = ".exe" if sys.platform == "win32" else ""
        ctx.run(ctx.repo / ".lake/build/bin" / f"{name}{suffix}", phase="execution", timeout=timeout, quiet=quiet)

    # File and harness checks do not need Lean build products.
    add("fast.daemon-safety", lambda: ctx.run("bash", "scripts/check-daemon-safety.sh"))
    add("fast.task-priority", lambda: ctx.run("bash", "scripts/check-task-priority.sh"))
    add("fast.runtime-boundary", lambda: run_python("tests/test-runtime-boundary.py"))
    add("fast.skill-budget", lambda: run_python("tests/test-skill-budget.py"))
    add(
        "fast.toolchain-registry-validation",
        lambda: ctx.run(sys.executable, "scripts/ci-toolchains.py", phase="execution", quiet=True),
    )
    add("fast.toolchain-ci-matrix", lambda: run_python("tests/test-toolchain-ci-matrix.py"))
    add("fast.macos-profile", lambda: run_python("tests/test-ci-macos.py"))
    add("fast.macos-platform-driver", lambda: run_python("tests/test-macos-platform-driver.py"))
    add("fast.toolchain-registry", lambda: run_python("tests/test-toolchain-registry.py"))
    add("fast.installed-mcp-smoke-harness", lambda: run_python("tests/test-installed-mcp-smoke.py"))
    add("fast.pipe-lines", lambda: run_python("tests/test-pipe-lines.py"))
    add("fast.project-sdk", lambda: run_python("tests/test-project-sdk.py"))
    add("fast.fixture-workspace", lambda: run_python("tests/test-fixture-workspace.py"))
    add("fast.process-watchdog", lambda: run_python("tests/test-process-watchdog.py"))
    add("fast.pid-receipts", lambda: run_python("tests/test-pid-receipts.py"))
    add("fast.ci-step-logging", lambda: run_python("tests/test-ci-steps.py"))

    # Staged installation consumers receive paths in their child environment only.
    def staged():
        work = ctx.work
        return {
            "BEAM_SESSION_ROOT": work / "sessions",
            "BEAM_TEST_INSTALLATION": work / "installation",
            "BEAM_TEST_PROJECT": work / "project",
        }

    add("fast.session-remedies", lambda: run_python("tests/test-session-remedies.py", overrides=staged()), "fast.stage")

    def installed_contract(case, *args) -> None:
        ctx.run(sys.executable, "-m", "beam_test.installed_contracts", case, *args)

    add(
        "fast.installed-root-discovery",
        lambda: installed_contract("root-discovery", ctx.work / "installation"),
        "fast.stage",
    )
    add("fast.cli-errors", lambda: run_python("tests/test-cli-errors.py", overrides=staged(), quiet=True), "fast.stage")
    add(
        "fast.partial-setup-doctor",
        lambda: run_python("tests/test-beam-doctor.py", overrides=staged(), quiet=True),
        "fast.stage",
    )
    add(
        "fast.client-doctor",
        lambda: run_python("tests/test-client-doctor.py", overrides=staged(), quiet=True),
        "fast.stage",
    )
    add("fast.client-doctor-native", lambda: run_python("tests/test-client-doctor-native.py", quiet=True), "fast.build")

    # Native/broker leaves require the one repository build, but not staging.
    add("fast.system-contracts", lambda: run_python("tests/test-system-contracts.py", quiet=True), "fast.build")
    add("fast.transaction", lambda: run_binary("beam-transaction-test", timeout=30), "fast.build")
    add("fast.prune-lock", lambda: run_binary("beam-prune-lock-test", timeout=30), "fast.build")
    add("fast.backend-process", lambda: run_binary("beam-backend-process-test"), "fast.build")
    add("fast.broker-transport", lambda: run_binary("beam-transport-test", timeout=30), "fast.build", "loopback")
    add("fast.broker-protocol", lambda: run_binary("beam-broker-protocol-test"), "fast.build")
    add("fast.broker-pending", lambda: run_binary("beam-broker-pending-test", timeout=60), "fast.build")
    add("fast.broker-document-state", lambda: run_binary("beam-broker-document-state-test"), "fast.build")
    add("fast.closing-model", lambda: run_binary("beam-closing-model-test"), "fast.build")
    add("fast.publication-ownership", lambda: run_binary("beam-publication-test"), "fast.build")
    add("fast.broker-open-docs", lambda: run_binary("beam-broker-open-docs-test"), "fast.build")
    add("fast.worker-recovery", lambda: run_python("tests/test-worker-recovery.py", quiet=True), "fast.build")
    add("fast.cli-daemon", lambda: run_binary("beam-cli-daemon-test", timeout=90), "fast.build", "loopback")
    add(
        "fast.interrupt-watcher",
        lambda: run_python("tests/test-interrupt-watcher.py", quiet=True),
        "fast.build",
        "loopback",
    )
    add("fast.feedback", lambda: run_binary("beam-feedback-test"), "fast.build")
    add("fast.mcp-render", lambda: run_binary("beam-mcp-render-test"), "fast.build")
    add("fast.mcp-projection", lambda: run_binary("beam-mcp-projection-test"), "fast.build")
    add(
        "fast.installation-manifest",
        lambda: run_python("tests/test-installation-manifest.py", quiet=True),
        "fast.build",
    )
    add(
        "fast.installation-construction",
        lambda: run_python("tests/test-installation-construction.py", quiet=True),
        "fast.build",
    )
    add(
        "fast.nonstandard-toolchain",
        lambda: run_python("tests/test-nonstandard-toolchain.py", timeout=180, quiet=True),
        "fast.build",
    )
    add("fast.installation-lookup", lambda: run_python("tests/test-installation-lookup.py", quiet=True), "fast.build")
    add(
        "fast.installation-entrypoints",
        lambda: run_python("tests/test-installation-entrypoints.py", quiet=True),
        "fast.build",
        "loopback",
    )
    add(
        "fast.lake-helper-lifetime",
        lambda: run_python("tests/test-lake-helper-lifetime.py", overrides=staged(), timeout=180, quiet=True),
        "fast.build",
        "fast.stage",
        "loopback",
    )
    add(
        "fast.lake-save-preflight",
        lambda: run_python("tests/test-lake-save-preflight.py", overrides=staged(), quiet=True),
        "fast.build",
        "fast.stage",
    )
    add("fast.save-trace-format", lambda: run_python("tests/test-save-trace-format.py", quiet=True), "fast.build")

    def save_finalization() -> None:
        try:
            run_python("tests/test-save-finalization.py", timeout=240, quiet=True)
        except BaseException:
            ctx.retain()
            raise

    add("fast.save-finalization", save_finalization, "fast.build", "loopback")
    add(
        "fast.mcp-protocol",
        lambda: run_binary(
            "beam-mcp-protocol-test", timeout=float(ctx.source.get("BEAM_MCP_PROTOCOL_TEST_WATCHDOG_SECONDS") or "240")
        ),
        "fast.build",
    )
    add("fast.mcp-application", lambda: run_python("tests/test-mcp-application.py", quiet=True), "fast.build")
    add("fast.daemon-smoke", lambda: run_binary("beam-daemon-smoke-test"), "fast.build", "loopback")
    add("fast.sync-concurrency", lambda: run_binary("beam-sync-concurrency-test"), "fast.build", "loopback")
    add("fast.daemon-save-stream", lambda: run_binary("beam-daemon-save-stream-test"), "fast.build", "loopback")
    add("fast.daemon-stream-contract", lambda: run_binary("beam-daemon-stream-contract-test"), "fast.build", "loopback")
    add("fast.sync-result", lambda: run_binary("beam-sync-result-test"), "fast.build")
    add("fast.daemon-backend-startup", lambda: run_binary("beam-daemon-backend-startup-test"), "fast.build", "loopback")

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
