# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Slow suite selections: the two-toolchain installation, its pytest tier and MCP stdio runs."""

import os
import sys
from pathlib import Path

from .installation_fixture import EXE, stage
from .preflight import elan_toolchain_directory, require_installation
from .runner import BUILD_TIMEOUT, Step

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


def _link_directory(target, link):
    """Link a directory without the Developer Mode that Windows symlinks need.

    On Windows the link is a junction, which `shutil.rmtree` removes without following.
    """
    if os.name == "nt":
        import _winapi

        _winapi.CreateJunction(str(target), str(link))
    else:
        link.symlink_to(target, target_is_directory=True)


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
        _link_directory(sdk, toolchains / elan_toolchain_directory(selector))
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


def slow_steps(ctx, *, include_installer_checks=True):
    """Return Slow-only work; shared steps are composed by the CLI."""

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
