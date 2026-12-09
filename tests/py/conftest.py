# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import filecmp
import os
import shutil
import sys
from pathlib import Path

import pytest
from beam_test import REPO_ROOT
from beam_test.fixture_files import link_or_copy
from beam_test.host_skips import host_skip, require_loopback
from beam_test.installation_fixture import EXE, PLUGIN, stage
from beam_test.installed_project import W_TEMPLATE, StagedInstallation
from beam_test.mcp_client import McpClient
from beam_test.preflight import REPO_TOOLCHAIN_MARKER, SLOW_TOOLCHAIN_MARKERS, admit_pinned_sdk, read_selector
from beam_test.test_env import prepare_execution_environment, require_unoptimized_python, startup_environment

# `failure_evidence` and the report hook that tells it a case failed; the leak and checkout guards.
pytest_plugins = ["beam_test.evidence", "beam_test.leaks"]


def pytest_configure():
    try:
        require_unoptimized_python()
    except SystemExit as error:
        pytest.exit(str(error), returncode=2)


TIERS = ("unit", "component", "integration", "slow")


def pytest_collection_modifyitems(config, items):
    """Every case selects exactly one tier. `uv run lint` owns the static checks on test sources."""
    problems = []
    for item in items:
        tiers = [tier for tier in TIERS if item.get_closest_marker(tier)]
        if len(tiers) != 1:
            problems.append(f"{item.nodeid}: needs exactly one tier marker ({', '.join(TIERS)}), has {tiers}")
    if problems:
        raise pytest.UsageError("test collection guard:\n" + "\n".join(problems))


@pytest.fixture
def skip_on_host(capsys):
    """Skip for an unsupported host premise, leaving a runner receipt; CI forbids host skips."""

    def skip(case, reason):
        with capsys.disabled():
            host_skip(case, reason)
        pytest.skip(reason)

    return skip


@pytest.fixture
def require_unprivileged(skip_on_host):
    """Permission-bit faults need an unprivileged POSIX account; root ignores the bits."""

    def require(case):
        if os.name == "posix" and os.geteuid() == 0:
            skip_on_host(case, "run as an unprivileged POSIX user")

    return require


@pytest.fixture
def require_host_tool(skip_on_host):
    def require(tool, case):
        if shutil.which(tool) is None:
            skip_on_host(case, f"install {tool} and put it on PATH")

    return require


@pytest.fixture(scope="session")
def checkout_binary():
    """Return a checkout build product; a missing one names the Lake target that builds it."""

    def binary(name):
        path = REPO_ROOT / ".lake/build/bin" / (name + EXE)
        if not path.is_file() or not os.access(path, os.X_OK):
            pytest.fail(f"missing checkout build product {path}; run `lake build {name}`", pytrace=False)
        return path

    return binary


@pytest.fixture(scope="session")
def repo_selector():
    """The checkout's own toolchain selector, from its `lean-toolchain`."""
    return read_selector(REPO_ROOT, REPO_TOOLCHAIN_MARKER)


@pytest.fixture(scope="session")
def repo_sdk(repo_selector):
    """The admitted SDK pinned by the checkout's `lean-toolchain`."""
    try:
        return admit_pinned_sdk(repo_selector)
    except SystemExit as error:
        pytest.fail(str(error), pytrace=False)


@pytest.fixture
def execution_env(tmp_path):
    """An owned execution environment for child processes; cases copy it before adding overrides."""
    return prepare_execution_environment(tmp_path / "env")


@pytest.fixture
def loopback():
    """Fail, not skip, without IPv4 loopback: Fast treats it as a host prerequisite."""
    try:
        require_loopback()
    except SystemExit as error:
        pytest.fail(str(error), pytrace=False)


@pytest.fixture(scope="session")
def checkout_installation(tmp_path_factory, repo_selector, repo_sdk):
    """Stage the checkout build once, for component cases whose contract is the installed layout.

    Fast stages it before this tier and names it in `BEAM_TEST_STAGED_CHECKOUT`. A named installation
    must hold this checkout's current executables, so a stale one fails instead of testing old builds.
    """
    if staged := os.environ.get("BEAM_TEST_STAGED_CHECKOUT"):
        root = Path(staged)
        build = REPO_ROOT / ".lake/build"
        stale = [
            installed
            for built, installed in (
                ("bin/beam-cli" + EXE, "libexec/beam-cli" + EXE),
                ("bin/lean-beam-mcp" + EXE, "libexec/lean-beam-mcp" + EXE),
                ("bin/beam-daemon" + EXE, "runtimes/0/bin/beam-daemon" + EXE),
                ("lib/" + PLUGIN, "runtimes/0/" + PLUGIN),
            )
            if not (build / built).is_file()
            or not (root / installed).is_file()
            or not filecmp.cmp(build / built, root / installed, shallow=False)
        ]
        if stale or not (root / "manifest.json").is_file():
            pytest.fail(
                f"BEAM_TEST_STAGED_CHECKOUT={root} is not a staging of this checkout's build "
                f"(differs: {', '.join(stale) or 'manifest.json'}); unset it to stage one",
                pytrace=False,
            )
        return root
    root = tmp_path_factory.mktemp("checkout-installation") / "installation"
    stage(root, repo=REPO_ROOT, admitted=(repo_selector, repo_sdk))
    return root


@pytest.fixture(scope="session")
def installed_runtime(repo_selector):
    """Use Fast's staged SDK. Projects and MCP clients belong to individual tests."""
    return _admit_staged([repo_selector])


@pytest.fixture(scope="session")
def w_template(installed_runtime, tmp_path_factory, repo_selector):
    """One `lake build` of `W_TEMPLATE`, shared by installed cases; only copies of it change."""
    template = installed_runtime.project(tmp_path_factory.mktemp("w-template"), toolchain=repo_selector)
    template.project(W_TEMPLATE)
    return template.root


@pytest.fixture
def w_project(installed_runtime, tmp_path, repo_selector, w_template):
    """The case's own copy of the built `W` project, which Lake trusts as built."""
    return installed_runtime.project(tmp_path, toolchain=repo_selector, template=w_template)


@pytest.fixture(scope="session")
def multi_toolchain_runtime():
    """Use Slow's staged repository and save-project SDKs."""
    selectors = [read_selector(REPO_ROOT, marker) for marker in SLOW_TOOLCHAIN_MARKERS]
    if selectors[0] == selectors[1]:
        pytest.fail("multi-toolchain tests require distinct repository and save-project selectors", pytrace=False)
    return _admit_staged(selectors)


@pytest.fixture(scope="session")
def second_installation(installed_runtime, tmp_path_factory):
    """An independent copy of the staged installation, for cases that need two installations.

    Files are hard-linked where the filesystem allows; no case may modify them in place.
    """
    root = tmp_path_factory.mktemp("second-installation") / "installation"
    shutil.copytree(installed_runtime.root, root, symlinks=True, copy_function=link_or_copy)
    return StagedInstallation.admit(str(root), list(installed_runtime.lean_by_toolchain))


def _admit_staged(selectors):
    # Admission reports a missing or incomplete installation with its recovery as SystemExit.
    try:
        return StagedInstallation.admit(os.environ.get("BEAM_TEST_INSTALLATION"), selectors)
    except SystemExit as error:
        pytest.fail(str(error), pytrace=False)


@pytest.fixture
def mcp_child(tmp_path):
    def start(action, *, timeout=3, **options):
        source = """
import json, os, subprocess, sys, time
from pathlib import Path

def reply():
    request = json.loads(sys.stdin.readline())
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": "reply"}), flush=True)
"""
        return McpClient(
            [sys.executable, "-c", source + action], cwd=tmp_path, env=startup_environment(), timeout=timeout, **options
        )

    return start
