# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import ctypes
import os
import shutil
import sys
import tempfile
import threading
from pathlib import Path

import pytest
from beam_test.host_skips import host_skip
from beam_test.installed_project import StagedInstallation
from beam_test.mcp_client import McpClient
from beam_test.test_env import require_unoptimized_python, startup_environment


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


def _process_resources():
    if sys.platform != "linux":
        return set(), set()
    # Query only this process and its children. The directory used to enumerate FDs
    # has already closed by the time its transient entry is read.
    children = set()
    for path in Path("/proc/self/task").glob("*/children"):
        try:
            children.update(map(int, path.read_text().split()))
        except FileNotFoundError:
            continue
    descriptors = set()
    for name in os.listdir("/proc/self/fd"):
        try:
            descriptors.add((int(name), os.readlink(f"/proc/self/fd/{name}")))
        except FileNotFoundError:
            continue
    return children, descriptors


@pytest.fixture(autouse=True)
def settled_unit_resources(request, tmp_path, tmp_path_factory, monkeypatch):
    """Detect unit test leaks after dependent fixture teardown."""
    if request.node.get_closest_marker("unit") is None:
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
    children, fds = _process_resources()
    threads = set(threading.enumerate()) - threads_before
    problems = []
    if remaining := sorted(children - children_before):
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
def installed_runtime(pytestconfig):
    """Use Fast's staged SDK. Projects and MCP clients belong to individual tests."""
    selector = (pytestconfig.rootpath / "lean-toolchain").read_text(encoding="utf-8").strip()
    return _admit_staged([selector])


@pytest.fixture(scope="session")
def multi_toolchain_runtime(pytestconfig):
    """Use Slow's staged repository and save-project SDKs."""
    selectors = [
        (pytestconfig.rootpath / marker).read_text(encoding="utf-8").strip()
        for marker in ("lean-toolchain", "tests/save_olean_project/lean-toolchain")
    ]
    if selectors[0] == selectors[1]:
        pytest.fail("multi-toolchain tests require distinct repository and save-project selectors", pytrace=False)
    return _admit_staged(selectors)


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
