# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Select Beam's test suites and connect their shared prerequisites."""

import argparse
import os
import sys
from pathlib import Path

from .fast_suite import fast_steps
from .host_skips import require_loopback
from .installation_fixture import EXE, stage
from .lsp_suite import lsp_steps
from .preflight import (
    FIXTURE_TOOLCHAIN_MARKER,
    REPO_TOOLCHAIN_MARKER,
    admit_pinned_sdk,
    elan_toolchain_directory,
    read_selector,
    require_installation,
)
from .runner import BUILD_TIMEOUT, Runner, Skipped, Step, SuiteContext
from .test_env import require_unoptimized_python, startup_environment, validate_scratch_base

ROOT = Path(__file__).resolve().parents[2]
# The installer suite stages several complete installations in one step.
_INSTALL_TIMEOUT = 3600
SUITES = ("unit", "fast", "slow", "lsp", "install", "maintainer", "lint", "all")
_SLOW_TARGETS = (
    "Beam.LSP:shared",
    "beam-cli",
    "beam-daemon",
    "beam-lake-helper-client-fixture",
    "lean-beam-mcp",
    "beam-installation-stage-fixture",
)
_TARGET_BUILD_ROOT_FILES = (
    "LICENSE",
    "Beam.lean",
    "lakefile.lean",
    "lake-manifest.json",
    "lean-toolchain",
    "validated-lean-toolchains",
    "compatible-lean-release-lines",
)


def parse_args(argv):
    parser = argparse.ArgumentParser(prog="beam-test", description=__doc__, allow_abbrev=False)
    parser.add_argument(
        "suites", nargs="+", choices=SUITES, metavar="SUITE", help=f"one or more of {', '.join(SUITES)}"
    )
    unit = parser.add_argument_group("unit options", "Adjust the Python run when `unit` is the only suite.")
    unit.add_argument("-k", metavar="EXPRESSION")
    unit.add_argument("-q", action="count", default=0)
    unit.add_argument("-v", action="count", default=0)
    unit.add_argument("-x", action="store_true")
    unit.add_argument("--durations", type=int)
    result = parser.parse_args(argv)
    if len(set(result.suites)) != len(result.suites):
        parser.error("name each suite once")
    if "all" in result.suites and len(result.suites) > 1:
        parser.error("`all` already selects every suite")
    if result.suites != ["unit"] and (
        result.k is not None or result.q or result.v or result.x or result.durations is not None
    ):
        parser.error("-k, -q, -v, -x and --durations apply only when `unit` is the only suite")
    if result.durations is None:
        result.durations = 5
    elif result.durations < 0:
        parser.error("--durations must be nonnegative")
    return result


def _pytest_unit(ctx, args=None):
    options = ["--durations", str(args.durations if args else 5)]
    if args:
        options.extend(["-q"] * args.q + ["-v"] * args.v)
        if args.k is not None:
            options.extend(["-k", args.k])
        if args.x:
            options.append("-x")
    else:
        options.append("-q")
    ctx.pytest("unit", *options)


def _admit(ctx, name, marker):
    selector = read_selector(ctx.repo, marker)
    sdk = next((sdk for pinned, sdk in ctx.sdks.values() if pinned == selector), None)
    if sdk is None:
        sdk = admit_pinned_sdk(selector, ctx.source)
    ctx.sdks[name] = (selector, sdk)


def _codex_harness(ctx):
    status = ctx.run("git", "status", "--short", "--untracked-files=no", quiet=True, timeout=30)
    if status.stdout:
        ctx.run(
            sys.executable,
            "tests/beam_test/host_skips.py",
            "codex-harness",
            "use a clean checkout to exercise task creation",
        )
        raise Skipped("tracked changes in checkout")
    ctx.run("bash", "tests/test-codex-harness.sh")


def _sync_target_sources(source: Path, workspace: Path) -> None:
    """Sync Beam sources into a persistent secondary-toolchain cache while preserving `.lake/build`."""
    workspace.mkdir(parents=True, exist_ok=True)
    expected: set[Path] = set()

    def sync_file(src: Path, rel: Path) -> None:
        expected.add(rel)
        dst = workspace / rel
        data = src.read_bytes()
        if dst.is_file() and dst.read_bytes() == data:
            return
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_bytes(data)

    for name in _TARGET_BUILD_ROOT_FILES:
        src = source / name
        if src.is_file():
            sync_file(src, Path(name))
    for tree in (Path("Beam"), Path(".lake/packages")):
        root = source / tree
        if not root.is_dir():
            continue
        for src in root.rglob("*"):
            if src.is_file():
                sync_file(src, src.relative_to(source))
        dst_root = workspace / tree
        if dst_root.is_dir():
            for existing in sorted(dst_root.rglob("*"), reverse=True):
                rel = existing.relative_to(workspace)
                if existing.is_file() and rel not in expected:
                    existing.unlink()
                elif existing.is_dir() and not any(existing.iterdir()):
                    existing.rmdir()


def _prepare_slow_installation(ctx):
    # Borrow exactly the admitted SDKs. Elan's mutable state belongs to this suite.
    elan = ctx.work / "elan"
    toolchains = elan / "toolchains"
    toolchains.mkdir(parents=True)
    admitted = dict(ctx.sdks.values())
    for selector, sdk in admitted.items():
        (toolchains / elan_toolchain_directory(selector)).symlink_to(sdk, target_is_directory=True)
    selectors = tuple(admitted)
    # Reuse the repo checkout's `.lake/build` for the repo toolchain, and maintain a persistent
    # incremental build workspace under `.lake/slow-target-cache/` for secondary toolchains.
    extra_target_builds = []
    for selector, sdk in admitted.items():
        if selector == ctx.selector:
            continue
        cache_root = ctx.repo / ".lake/slow-target-cache" / elan_toolchain_directory(selector)
        _sync_target_sources(ctx.repo, cache_root)
        sdk_path = Path(sdk).resolve()
        lake = sdk_path / "bin" / f"lake{EXE}"
        lean = sdk_path / "bin" / f"lean{EXE}"
        ctx.run(
            lake,
            "-d",
            cache_root,
            "build",
            "Beam.LSP:shared",
            "beam-daemon",
            phase="construction",
            quiet=True,
            timeout=BUILD_TIMEOUT,
            overrides={
                "LEAN": lean,
                "LEAN_SYSROOT": sdk_path,
                "LAKE_HOME": None,
                "LEAN_PATH": None,
                "LEAN_SRC_PATH": None,
                "LEAN_CC": None,
                "LEAN_AR": None,
                "LEAN_ABORT_ON_PANIC": None,
            },
        )
        extra_target_builds.append((selector, lean, cache_root))
    installation = ctx.work / "install-root/current"
    stage(
        installation,
        repo=ctx.repo,
        admitted=(ctx.selector, ctx.sdk),
        build_env=ctx.env("construction", {"ELAN_HOME": elan}),
        extra_target_builds=extra_target_builds,
    )
    require_installation(installation, selectors, ["bin/lean-beam", "bin/lean-beam-mcp"])


def _slow_pytest(ctx):
    # Slow cases run the two-toolchain installation's own processes; owners listen on loopback.
    try:
        ctx.pytest(
            "slow",
            "-q",
            "--durations",
            "5",
            overrides={
                "ELAN_HOME": ctx.work / "elan",
                "BEAM_TEST_INSTALLATION": (ctx.work / "install-root/current").resolve(strict=True),
            },
        )
    except BaseException:
        ctx.retain()
        raise


def _slow_steps(ctx, *, include_installer_checks=True):
    def installed(*command, timeout=None, **overrides):
        ctx.run(
            *command,
            timeout=timeout,
            overrides={
                "ELAN_HOME": ctx.work / "elan",
                "BEAM_TEST_INSTALLATION": (ctx.work / "install-root/current").resolve(strict=True),
                **overrides,
            },
        )

    def stdio(*args, **overrides):
        installed(
            sys.executable,
            "tests/test-mcp-stdio.py",
            *args,
            "--timeout",
            ctx.source.get("BEAM_MCP_STDIO_TIMEOUT") or "60",
            **overrides,
        )

    steps = []
    if include_installer_checks:
        steps.extend(
            [
                Step(
                    "slow.install-publication",
                    lambda: ctx.run("bash", "tests/test-install-publication.sh", phase="construction"),
                ),
                Step("slow.install-lock", lambda: ctx.run("bash", "tests/test-install-lock.sh", phase="construction")),
            ]
        )
    steps.extend(
        [
            Step("slow.build", lambda: ctx.build(*_SLOW_TARGETS), ("sdk.repo", "sdk.fixture", "loopback")),
            Step("slow.stage", lambda: _prepare_slow_installation(ctx), ("slow.build",)),
            Step("python.slow", lambda: _slow_pytest(ctx), ("slow.stage", "loopback")),
            Step(
                "slow.mcp-stdio",
                lambda: stdio(
                    "--iterations",
                    ctx.source.get("BEAM_MCP_STDIO_ITERATIONS") or "4",
                    "--restart-cycles",
                    ctx.source.get("BEAM_MCP_STDIO_RESTART_CYCLES") or "3",
                    BEAM_MCP_STDIO_SERVER_TRACE=ctx.source.get("BEAM_MCP_STDIO_SERVER_TRACE") or "1",
                ),
                ("slow.stage",),
            ),
            Step(
                "slow.mcp-multi-toolchain", lambda: stdio("--scenario", "multi-toolchain-workspaces"), ("slow.stage",)
            ),
        ]
    )
    return steps


def run_suite(suites, args, repo, scratch_base, source):
    runner = Runner()
    try:
        _run_selected(runner, suites, args, repo, scratch_base, source)
    except KeyboardInterrupt:
        # Each suite context has already removed or retained its scratch while unwinding.
        runner.summary()
        print("[beam-test] interrupted; later steps did not run", file=sys.stderr, flush=True)
        return 130
    return runner.summary()


def _run_selected(runner, suites, args, repo, scratch_base, source):
    sdks = {}
    selected = set(SUITES[:-1]) if "all" in suites else set(suites)

    def context(name):
        return SuiteContext(name, repo, scratch_base, source, runner, sdks)

    with context("checks") as ctx:
        steps = []
        if selected & {"unit", "fast", "slow", "lsp"}:
            steps.append(Step("sdk.repo", lambda: _admit(ctx, "repo", REPO_TOOLCHAIN_MARKER)))
        if "slow" in selected:
            steps.append(Step("sdk.fixture", lambda: _admit(ctx, "fixture", FIXTURE_TOOLCHAIN_MARKER)))
        if selected & {"fast", "slow"}:
            steps.append(Step("loopback", require_loopback))
        if "lint" in selected:
            steps.extend(
                [
                    Step(
                        "shell-lint",
                        lambda: ctx.run("bash", "scripts/lint-shell.sh", overrides={"SHELLCHECK_FORMAT": "gcc"}),
                    ),
                    Step("python-lint", lambda: ctx.run(sys.executable, "-m", "beam_test.lint", "--check", "python")),
                ]
            )
        if selected & {"fast", "lint"}:
            steps.append(Step("markdown", lambda: ctx.run("bash", "scripts/check-markdown-links.sh")))
        if selected & {"unit", "fast", "lint"}:
            steps.extend(
                [
                    Step("daemon-safety", lambda: ctx.run("bash", "scripts/check-daemon-safety.sh")),
                    Step("task-priority", lambda: ctx.run("bash", "scripts/check-task-priority.sh")),
                ]
            )
        if selected & {"fast", "maintainer"}:
            steps.append(Step("defensive-isolation", lambda: ctx.run("bash", "tests/test-validate-defensive.sh")))
        if "maintainer" in selected:
            steps.extend(
                [
                    Step("maintainer.macos-profile", lambda: ctx.run(sys.executable, "tests/test-ci-macos.py")),
                    Step(
                        "maintainer.macos-platform-driver",
                        lambda: ctx.run(sys.executable, "tests/test-macos-platform-driver.py"),
                    ),
                    Step("codex-harness", lambda: _codex_harness(ctx)),
                ]
            )
        if selected & {"unit", "fast"}:
            steps.append(Step("python.unit", lambda: _pytest_unit(ctx, args if selected == {"unit"} else None)))
        # Fast runs the pure cases with its runtime cases, from its own build.
        if "unit" in selected and "fast" not in selected:
            steps.extend(
                [
                    Step("unit.build", lambda: ctx.build("beam-fast-test"), ("sdk.repo",)),
                    Step("lean.pure", lambda: ctx.lean_cases("pure"), ("unit.build",)),
                ]
            )
        runner.execute(steps)

    for name, make_steps in (
        ("fast", fast_steps),
        ("slow", lambda ctx: _slow_steps(ctx, include_installer_checks="install" not in selected)),
        ("lsp", lsp_steps),
    ):
        if name in selected:
            with context(name) as ctx:
                runner.execute(make_steps(ctx))
    if "install" in selected:
        # Keep the installer's cleanup and retained evidence in its own scratch lifecycle.
        with context("installer") as ctx:
            runner.execute(
                [
                    Step(
                        "install",
                        lambda: ctx.run(
                            "bash", "tests/test-beam-install.sh", phase="construction", timeout=_INSTALL_TIMEOUT
                        ),
                    )
                ]
            )


def validate_repo(repo):
    for marker in ("lakefile.lean", "lean-toolchain", "pyproject.toml", "tests/beam_test/cli.py"):
        if not (repo / marker).is_file():
            raise ValueError(f"{repo} is not a lean-beam test checkout (missing {marker})")


def main(argv=None):
    require_unoptimized_python()
    args = parse_args(argv)
    try:
        validate_repo(ROOT)
        base = validate_scratch_base(os.environ.get("BEAM_TEST_TMP_ROOT") or "/tmp")
    except (OSError, ValueError) as error:
        print(f"beam-test: {error}", file=sys.stderr)
        return 2
    source = startup_environment()
    for key in ("BEAM_TEST_INSTALLATION", "SHELLOPTS", "BASHOPTS"):
        source.pop(key, None)
    return run_suite(args.suites, args, ROOT, base, source)
