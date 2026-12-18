# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Checkout build products and staged installations, as pytest fixtures.

`products` names a checkout build product; requesting it makes a test `process` level.
`installation` stages the checkout's build once per run, for `installed` tests, and `toolchains`
stages a two-toolchain installation, for `multitoolchain` tests. Staging happens on first use,
behind a lock in the run's scratch, so concurrent pytest workers share one installation, and it
always stages the current build: nothing is reused from an earlier run.
"""

from __future__ import annotations

import contextlib
import os
import re
import shutil
import sys
import tempfile
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path
from types import MappingProxyType

import pytest

from . import REPO_ROOT, processes
from .env import build_environment, case_environment
from .installed_project import W_TEMPLATE, InstalledProject
from .json_wire import decode_json
from .mcp import Client
from .scratch import exclusive, link_directory, link_or_copy, scratch_root
from .sdk import (
    FIXTURE_TOOLCHAIN_MARKER,
    REPO_TOOLCHAIN_MARKER,
    admit,
    admit_installation,
    admit_pinned_sdk,
    elan_toolchain_directory,
    exe,
    lake,
    lean,
    read_selector,
)

# The checkout's `Beam.LSP:shared` build product, as staged beside each target's daemon.
PLUGIN = {"darwin": "libbeam_Beam_LSP.dylib", "win32": "beam_Beam_LSP.dll"}.get(sys.platform, "libbeam_Beam_LSP.so")
_BUILD = REPO_ROOT / ".lake/build"
# Sources a secondary toolchain's build needs; its `.lake/build` persists between runs.
_TARGET_BUILD_ROOT_FILES = (
    "LICENSE",
    "Beam.lean",
    "lakefile.lean",
    "lake-manifest.json",
    "lean-toolchain",
    "validated-lean-toolchains",
    "compatible-lean-release-lines",
)


def product(name):
    """A checkout build product; a missing one names the Lake target that builds it."""
    path = _BUILD / "bin" / exe(name)
    if not path.is_file() or not os.access(path, os.X_OK):
        pytest.fail(f"missing checkout build product {path}; run `lake build {name}`", pytrace=False)
    return path


def stage(
    root, *, admitted, work, extra_target=None, extra_target_builds=(), elan_home=None, constructor_overrides=None
):
    """Stage the checkout's build into `root` with the Lean stage fixture.

    `extra_target` is a further `lean` to record as a runtime; `extra_target_builds` are
    `(selector, lean, workspace)` triples whose Beam builds to stage beside the checkout's.
    """
    selector, sdk = admitted
    env = build_environment(work, {"ELAN_HOME": elan_home} if elan_home else None)
    prefix = processes.run([lean(sdk), "--print-prefix"], cwd=REPO_ROOT, env=env, timeout=15)
    reported = Path(prefix.stdout.strip()) if prefix.returncode == 0 and prefix.stdout.strip() else None
    if reported is None or not reported.is_absolute() or reported.resolve() != Path(sdk):
        raise SystemExit(
            f"Admitted SDK prefix mismatch for {selector}: lean reports {prefix.stdout.strip()!r}, "
            f"but the admitted SDK is {sdk}. Repair the host Elan selector and retry."
        )
    commit = processes.run(["git", "rev-parse", "HEAD"], cwd=REPO_ROOT, env=env, timeout=15)
    assert commit.returncode == 0, commit.stderr
    extra = ["--extra-lean", str(extra_target)] if extra_target is not None else []
    for extra_selector, extra_lean, workspace in extra_target_builds:
        extra += ["--target-build", str(extra_selector), str(extra_lean), str(workspace)]
    constructor_env = dict(env, **(constructor_overrides or {}))
    command = [product("beam-installation-stage-fixture"), REPO_ROOT, root, lean(sdk), selector]
    result = processes.run([*command, commit.stdout.strip(), *extra], cwd=REPO_ROOT, env=constructor_env, timeout=90)
    assert result.returncode == 0, f"{result.stdout}\n{result.stderr}"


def frontend_member(root, name):
    """Frontend `name`'s path relative to an installation root, as the installation's record names it
    (`Beam.Installation` owns the layout; tests read it from the record)."""
    return decode_json((Path(root) / "manifest.json").read_bytes())["components"]["frontends"][name]


@dataclass(frozen=True)
class StagedInstallation:
    """A staged installation. Each test owns its projects and child state."""

    root: Path
    lean_by_toolchain: Mapping[str, Path]
    # The SDK store its children select toolchains from.
    elan_home: Path | None = None

    @classmethod
    def admit(cls, root, selectors, elan_home=None):
        root = Path(root).resolve()
        targets = admit_installation(root, selectors, [f"bin/{exe('lean-beam')}", f"bin/{exe('lean-beam-mcp')}"])
        lean_by_toolchain = MappingProxyType({selector: root / target["lean"] for selector, target in targets.items()})
        return cls(root, lean_by_toolchain, elan_home)

    def read_staged_identity(self):
        """The manifest, after checking the identity fields its version reports print."""
        manifest = decode_json((self.root / "manifest.json").read_bytes())
        assert re.fullmatch(r"[0-9a-f]{64}", manifest.get("payloadHash", "")), manifest
        assert re.fullmatch(r"[0-9a-f]{40}", manifest.get("sourceCommit", "")), manifest
        return manifest

    def _owned(self):
        return {"ELAN_HOME": str(self.elan_home)} if self.elan_home else None

    def project(self, base, *, toolchain, template=None):
        """A project under `base`; `template` is a built project root to copy, which Lake trusts as is."""
        project = InstalledProject(base, self.root, self.lean_by_toolchain[toolchain], toolchain, self._owned())
        if template is not None:
            shutil.copytree(template, project.root, symlinks=True)
        return project

    def mcp(self, *, cwd, timeout, label="mcp"):
        """The installed MCP server, run from `cwd` in a fresh child environment under it."""
        env = case_environment(Path(tempfile.mkdtemp(prefix="mcp-env-", dir=cwd)), self._owned())
        return Client([self.root / "bin" / exe("lean-beam-mcp")], cwd=cwd, env=env, timeout=timeout, label=label)


def _shared_root(tmp_path_factory, config):
    """Scratch shared by this run's pytest workers: an xdist worker's base is one level below it."""
    base = tmp_path_factory.getbasetemp()
    return base.parent if hasattr(config, "workerinput") else base


def _done(root):
    return root.parent / (root.name + ".done")


def rebuildable(root):
    """Mark `root`, a completed build in session or module scratch, as one a rerun makes again."""
    _done(root).write_bytes(b"")
    return root


def discard_shared_builds(root):
    """Delete the builds under the run's pytest scratch `root` marked `rebuildable`: a rerun makes
    them again, so a failed run's kept scratch holds its tests' own evidence (and any build that
    failed), not copies of the installation."""
    for done in [*root.glob("*.done"), *root.glob("*/*.done")]:
        shutil.rmtree(done.with_suffix(""), ignore_errors=True)
        done.unlink()


def _once(root, build):
    """Run `build(root)` unless a worker already completed it; failures are not cached."""
    root.parent.mkdir(parents=True, exist_ok=True)
    with exclusive(root.parent / (root.name + ".lock")):
        if not _done(root).exists():
            if root.exists():
                shutil.rmtree(root)
            build(root)
            rebuildable(root)
    return root


@pytest.fixture(scope="session")
def repo_selector():
    """The checkout's own toolchain selector, from its `lean-toolchain`."""
    return read_selector(REPO_ROOT, REPO_TOOLCHAIN_MARKER)


@pytest.fixture(scope="session")
def repo_sdk(repo_selector):
    """The admitted SDK the checkout's `lean-toolchain` pins."""
    try:
        return admit_pinned_sdk(repo_selector)
    except SystemExit as error:
        pytest.fail(str(error), pytrace=False)


@pytest.fixture(scope="session")
def products():
    """Look up checkout build products. Requesting it makes a test `process` level."""
    return product


@pytest.fixture(scope="session")
def installation(tmp_path_factory, pytestconfig, repo_selector, repo_sdk):
    """The checkout's current build, staged once per run. Requesting it makes a test `installed`."""
    shared = _shared_root(tmp_path_factory, pytestconfig) / "staged"
    admitted = (repo_selector, repo_sdk)
    return _once(shared / "installation", lambda root: stage(root, admitted=admitted, work=shared / "work"))


def _admitted(root, selectors, elan_home=None):
    """Admit a staged installation for session fixtures. Admission exits like a CLI; a fixture fails
    instead, because an exit escaping a session fixture leaves pytest's own bookkeeping broken for
    every later test that requests it."""
    try:
        return StagedInstallation.admit(root, selectors, elan_home)
    except SystemExit as error:
        pytest.fail(str(error), pytrace=False)


@pytest.fixture(scope="session")
def installed_runtime(installation, repo_selector):
    """The staged installation. Projects and MCP clients belong to individual tests."""
    return _admitted(installation, [repo_selector])


@pytest.fixture(scope="session")
def second_installation(installed_runtime, tmp_path_factory):
    """An independent copy of the staged installation, for tests that need two installations.

    Files are hard-linked where the filesystem allows; no test may modify them in place.
    """
    directory = tmp_path_factory.mktemp("second-installation")
    root = directory / "installation"
    shutil.copytree(installed_runtime.root, root, symlinks=True, copy_function=link_or_copy)
    rebuildable(directory)
    return _admitted(root, list(installed_runtime.lean_by_toolchain))


@pytest.fixture(scope="session")
def w_template(installed_runtime, tmp_path_factory, pytestconfig, repo_selector):
    """One `lake build` of `W_TEMPLATE` per run, shared by installed tests; only copies of it change."""
    base = _once(
        _shared_root(tmp_path_factory, pytestconfig) / "w-template",
        lambda base: installed_runtime.project(base, toolchain=repo_selector).project(W_TEMPLATE),
    )
    return installed_runtime.project(base, toolchain=repo_selector).root


@pytest.fixture
def w_project(installed_runtime, tmp_path, repo_selector, w_template):
    """The test's own copy of the built `W` project, which Lake trusts as built."""
    return installed_runtime.project(tmp_path, toolchain=repo_selector, template=w_template)


def _sync_sources(workspace):
    """Mirror Beam's sources into a secondary-toolchain workspace, keeping its `.lake/build`."""
    workspace.mkdir(parents=True, exist_ok=True)
    expected = set()

    def sync(source, relative):
        expected.add(relative)
        destination = workspace / relative
        data = source.read_bytes()
        if not (destination.is_file() and destination.read_bytes() == data):
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(data)

    for name in _TARGET_BUILD_ROOT_FILES:
        if (REPO_ROOT / name).is_file():
            sync(REPO_ROOT / name, Path(name))
        else:
            (workspace / name).unlink(missing_ok=True)
    for tree in (Path("Beam"), Path(".lake/packages")):
        for source in (REPO_ROOT / tree).rglob("*") if (REPO_ROOT / tree).is_dir() else ():
            if source.is_file():
                sync(source, source.relative_to(REPO_ROOT))
        for existing in sorted((workspace / tree).rglob("*"), reverse=True) if (workspace / tree).is_dir() else ():
            if existing.is_file() and existing.relative_to(workspace) not in expected:
                existing.unlink()
            elif existing.is_dir() and not any(existing.iterdir()):
                existing.rmdir()


def _toolchain_workspace(selector):
    """A secondary toolchain's incremental Beam build, shared by runs: under the scratch root, outside
    the checkout, so a reboot that clears a tmpfs root evicts it. Its `.lock` sibling serializes runs."""
    return scratch_root() / "beam-test-toolchain-cache" / elan_toolchain_directory(selector)


def _stage_toolchains(root, work, admitted):
    """Stage both toolchains into `root`, with a private SDK store that borrows exactly them."""
    elan = root.parent / "elan"
    shutil.rmtree(elan, ignore_errors=True)
    (elan / "toolchains").mkdir(parents=True)
    for selector, sdk in admitted:
        link_directory(sdk, elan / "toolchains" / elan_toolchain_directory(selector))
    (repo_selector, repo_sdk), *others = admitted
    extra = []
    with contextlib.ExitStack() as held:
        for selector, sdk in others:
            # A cold build of this target costs about 50 s; an unchanged one, a Lake no-op.
            workspace = _toolchain_workspace(selector)
            workspace.parent.mkdir(parents=True, exist_ok=True)
            # Held through staging, which copies this workspace's build products.
            held.enter_context(exclusive(workspace.parent / (workspace.name + ".lock")))
            _sync_sources(workspace)
            sdk = Path(sdk).resolve()
            built = processes.run(
                [lake(sdk), "-d", workspace, "build", "Beam.LSP:shared", "beam-daemon"],
                cwd=REPO_ROOT,
                env=build_environment(work, {"LEAN": lean(sdk), "LEAN_SYSROOT": sdk}),
                timeout=3600,
            )
            assert built.returncode == 0, f"{built.stdout}\n{built.stderr}"
            extra.append((selector, lean(sdk), workspace))
        stage(root, admitted=(repo_selector, repo_sdk), work=work, extra_target_builds=extra, elan_home=elan)
    return elan


@pytest.fixture(scope="session")
def toolchains(tmp_path_factory, pytestconfig, repo_selector, repo_sdk):
    """A two-toolchain installation. Requesting it makes a test `multitoolchain` level."""
    try:
        fixture = admit(REPO_ROOT, FIXTURE_TOOLCHAIN_MARKER)
    except SystemExit as error:
        pytest.fail(str(error), pytrace=False)
    if fixture[0] == repo_selector:
        pytest.fail("multi-toolchain tests require distinct repository and save-project selectors", pytrace=False)
    shared = _shared_root(tmp_path_factory, pytestconfig) / "toolchains"
    root = _once(
        shared / "installation",
        lambda root: _stage_toolchains(root, shared / "work", [(repo_selector, repo_sdk), fixture]),
    )
    return _admitted(root, [repo_selector, fixture[0]], elan_home=shared / "elan")
