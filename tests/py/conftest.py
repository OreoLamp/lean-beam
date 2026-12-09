# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import contextlib
import ctypes
import filecmp
import os
import shutil
import sys
import tempfile
import threading
import time
from pathlib import Path

import pytest
from beam_test.fixture_files import link_or_copy
from beam_test.host_skips import host_skip, require_loopback
from beam_test.installation_fixture import EXE, stage
from beam_test.installed_project import StagedInstallation
from beam_test.mcp_client import McpClient
from beam_test.preflight import REPO_TOOLCHAIN_MARKER, SLOW_TOOLCHAIN_MARKERS, admit_pinned_sdk, read_selector
from beam_test.test_env import prepare_execution_environment, require_unoptimized_python, startup_environment

# `failure_evidence` and the report hook that tells it a case failed.
pytest_plugins = ["beam_test.evidence"]


def pytest_configure():
    try:
        require_unoptimized_python()
    except SystemExit as error:
        pytest.exit(str(error), returncode=2)


@pytest.fixture(scope="session")
def adopt_fixture_descendants():
    if sys.platform != "linux":
        yield
        return
    # Keep orphaned fixture descendants visible after their original parent exits.
    prctl = ctypes.CDLL(None, use_errno=True).prctl
    pr_set_child_subreaper, pr_get_child_subreaper = 36, 37
    previous = ctypes.c_int()
    if prctl(pr_get_child_subreaper, ctypes.byref(previous), 0, 0, 0) != 0:
        raise OSError(ctypes.get_errno(), "could not read child subreaper status")
    if prctl(pr_set_child_subreaper, 1, 0, 0, 0) != 0:
        raise OSError(ctypes.get_errno(), "could not adopt fixture descendants")
    try:
        yield
    finally:
        if prctl(pr_set_child_subreaper, previous.value, 0, 0, 0) != 0:
            raise OSError(ctypes.get_errno(), "could not restore child subreaper status")


def _children():
    children = set()
    for path in Path("/proc/self/task").glob("*/children"):
        try:
            children.update(map(int, path.read_text().split()))
        except FileNotFoundError:
            continue
    return children


def _running_children(baseline, settle=5.0):
    """Reap exited descendants this subreaper adopted; return new children still running after a bounded settle.

    A fixture's helpers can outlive it briefly and are reparented here: an installed owner's daemon and
    backends once the owner exits, and a fixture killed by its own signal cannot reap its signalling child.
    A zombie has settled; only a running process is a leak. Unit cases get neither allowance: any new
    child of theirs is a leak.
    """
    if sys.platform != "linux":
        return []
    deadline = time.monotonic() + settle
    while True:
        running = []
        for pid in _children() - baseline:
            try:
                state = Path(f"/proc/{pid}/stat").read_text().rpartition(")")[2].split()[0]
            except FileNotFoundError:
                continue
            if state == "Z":
                with contextlib.suppress(ChildProcessError):
                    os.waitpid(pid, os.WNOHANG)
            else:
                running.append(pid)
        if not running or time.monotonic() >= deadline:
            return sorted(running)
        time.sleep(0.05)


def _process_resources():
    if sys.platform != "linux":
        return set(), set()
    # Query only this process and its children. The directory used to enumerate FDs
    # has already closed by the time its transient entry is read.
    children = _children()
    descriptors = set()
    for name in os.listdir("/proc/self/fd"):
        try:
            descriptors.add((int(name), os.readlink(f"/proc/self/fd/{name}")))
        except FileNotFoundError:
            continue
    return children, descriptors


@pytest.fixture(autouse=True)
def settled_resources(request, tmp_path, tmp_path_factory, monkeypatch):
    """Detect test leaks after dependent fixture teardown, in every marked tier."""
    if not any(request.node.get_closest_marker(marker) for marker in ("unit", "component", "integration", "slow")):
        yield
        return
    request.getfixturevalue("adopt_fixture_descendants")
    # Keep automatic allocations separate from the case's declared tmp_path inputs.
    temp = tmp_path_factory.mktemp("ambient-temp")
    monkeypatch.setenv("TMPDIR", str(temp))
    monkeypatch.setattr(tempfile, "tempdir", str(temp))
    children_before, fds_before = _process_resources()
    threads_before = set(threading.enumerate())
    yield
    if request.node.get_closest_marker("unit"):
        remaining = sorted(_children() - children_before)
    else:
        remaining = _running_children(children_before)
    _, fds = _process_resources()
    threads = set(threading.enumerate()) - threads_before
    problems = []
    if remaining:
        problems.append(f"fixture children still present: {remaining}")
    if remaining := sorted(fds - fds_before):
        problems.append(f"file descriptors still open: {remaining}")
    if threads:
        problems.append(f"threads still running: {sorted(thread.name for thread in threads)}")
    if leftovers := sorted(path.name for path in temp.iterdir()):
        problems.append(f"TMPDIR entries still present: {leftovers}")
    if roots := sorted(str(path.relative_to(tmp_path)) for path in tmp_path.rglob("beam-mcp-environment-*")):
        problems.append(f"MCP environment roots still present: {roots}")
    if problems:
        pytest.fail("\n".join(problems), pytrace=False)


@pytest.fixture
def require_host_tool(capsys):
    def require(tool, case):
        if shutil.which(tool) is None:
            reason = f"install {tool} and put it on PATH"
            with capsys.disabled():
                host_skip(case, reason)
            pytest.skip(reason)

    return require


@pytest.fixture(scope="session")
def checkout_binary(pytestconfig):
    """Return a checkout build product; a missing one names the Lake target that builds it."""

    def binary(name):
        path = pytestconfig.rootpath / ".lake/build/bin" / (name + EXE)
        if not path.is_file() or not os.access(path, os.X_OK):
            pytest.fail(f"missing checkout build product {path}; run `lake build {name}`", pytrace=False)
        return path

    return binary


@pytest.fixture(scope="session")
def repo_selector(pytestconfig):
    """The checkout's own toolchain selector, from its `lean-toolchain`."""
    return read_selector(pytestconfig.rootpath, REPO_TOOLCHAIN_MARKER)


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
def checkout_installation(pytestconfig, tmp_path_factory, repo_selector, repo_sdk):
    """Stage the checkout build once, for component cases whose contract is the installed layout.

    Fast stages it before this tier and names it in `BEAM_TEST_STAGED_CHECKOUT`. A named installation
    must hold this checkout's current executables, so a stale one fails instead of testing old builds.
    """
    if staged := os.environ.get("BEAM_TEST_STAGED_CHECKOUT"):
        root = Path(staged)
        build = pytestconfig.rootpath / ".lake/build/bin"
        stale = [
            name
            for name, installed in (
                ("beam-cli", "libexec/beam-cli"),
                ("lean-beam-mcp", "libexec/lean-beam-mcp"),
                ("beam-daemon", "runtimes/0/bin/beam-daemon"),
            )
            if not (root / (installed + EXE)).is_file()
            or not filecmp.cmp(build / (name + EXE), root / (installed + EXE), shallow=False)
        ]
        if stale or not (root / "manifest.json").is_file():
            pytest.fail(
                f"BEAM_TEST_STAGED_CHECKOUT={root} is not a staging of this checkout's build "
                f"(differs: {', '.join(stale) or 'manifest.json'}); unset it to stage one",
                pytrace=False,
            )
        return root
    root = tmp_path_factory.mktemp("checkout-installation") / "installation"
    stage(root, repo=pytestconfig.rootpath, admitted=(repo_selector, repo_sdk))
    return root


@pytest.fixture(scope="session")
def installed_runtime(repo_selector):
    """Use Fast's staged SDK. Projects and MCP clients belong to individual tests."""
    return _admit_staged([repo_selector])


@pytest.fixture(scope="session")
def multi_toolchain_runtime(pytestconfig):
    """Use Slow's staged repository and save-project SDKs."""
    selectors = [read_selector(pytestconfig.rootpath, marker) for marker in SLOW_TOOLCHAIN_MARKERS]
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
