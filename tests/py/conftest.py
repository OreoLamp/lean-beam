# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import ast
import contextlib
import ctypes
import filecmp
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path

import psutil
import pytest
from beam_test import REPO_ROOT
from beam_test.fixture_files import link_or_copy
from beam_test.host_skips import host_skip, require_loopback
from beam_test.installation_fixture import EXE, PLUGIN, stage
from beam_test.installed_project import W_TEMPLATE, StagedInstallation
from beam_test.lint import FENCED_PY_TESTS
from beam_test.mcp_client import McpClient
from beam_test.mcp_scenarios import LIVE_ENVIRONMENT_ROOTS
from beam_test.preflight import REPO_TOOLCHAIN_MARKER, SLOW_TOOLCHAIN_MARKERS, admit_pinned_sdk, read_selector
from beam_test.process_tree import CASE_MARKER, marked_processes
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


TIERS = ("unit", "component", "integration", "slow")


def _children():
    """PIDs of this process's direct children (on Linux, including adopted orphans)."""
    with contextlib.suppress(psutil.NoSuchProcess):
        return {child.pid for child in psutil.Process().children()}
    return set()


def _running(pid):
    """Whether `pid` still runs; reap it if it is an exited child of this process."""
    try:
        if psutil.Process(pid).status() != psutil.STATUS_ZOMBIE:
            return True
    except psutil.NoSuchProcess:
        return False
    with contextlib.suppress(ChildProcessError):
        os.waitpid(pid, os.WNOHANG)
    return False


def _running_children(baseline, settle):
    """Reap exited children this subreaper adopted; return new children still running after `settle` seconds.

    A fixture's helpers can outlive it briefly and are reparented here: an installed owner's daemon and
    backends once the owner exits, and a fixture killed by its own signal cannot reap its signalling child.
    A zombie has settled; only a running process is a leak.
    """
    deadline = time.monotonic() + settle
    while True:
        running = sorted(pid for pid in _children() - baseline if _running(pid))
        if not running or time.monotonic() >= deadline:
            return running
        time.sleep(0.05)


def _kill(pids):
    """Kill leaked processes so they cannot poison later cases' baselines."""
    processes = []
    for pid in pids:
        with contextlib.suppress(psutil.NoSuchProcess):
            process = psutil.Process(pid)
            process.kill()
            processes.append(process)
    psutil.wait_procs(processes, timeout=5)
    for pid in pids:
        _running(pid)


def _open_descriptors():
    if sys.platform != "linux":
        return set()
    # The directory used to enumerate FDs has already closed by the time its transient entry is read.
    descriptors = set()
    for name in os.listdir("/proc/self/fd"):
        with contextlib.suppress(FileNotFoundError):
            descriptors.add((int(name), os.readlink(f"/proc/self/fd/{name}")))
    return descriptors


@pytest.fixture(autouse=True)
def settled_resources(request, tmp_path, tmp_path_factory, monkeypatch):
    """Detect test leaks after dependent fixture teardown; the collection guard makes every case marked."""
    request.getfixturevalue("adopt_fixture_descendants")
    unit = request.node.get_closest_marker("unit") is not None
    # Keep automatic allocations separate from the case's declared tmp_path inputs.
    temp = tmp_path_factory.mktemp("ambient-temp")
    monkeypatch.setenv("TMPDIR", str(temp))
    monkeypatch.setattr(tempfile, "tempdir", str(temp))
    marker = f"{os.getpid()}-{uuid.uuid4().hex}"
    monkeypatch.setenv(CASE_MARKER, marker)
    children_before, fds_before = _children(), _open_descriptors()
    threads_before = set(threading.enumerate())
    yield
    # Unit cases get no allowance: any new child of theirs, even an unreaped one, is a leak.
    leaked = sorted(_children() - children_before) if unit else _running_children(children_before, 5.0)
    if sys.platform != "linux" and not unit:
        leaked = sorted(set(leaked) | set(marked_processes(marker)))
    _kill(leaked)
    fds = _open_descriptors()
    threads = set(threading.enumerate()) - threads_before
    problems = []
    if leaked:
        problems.append(f"fixture processes still running (killed): {leaked}")
    if remaining := sorted(fds - fds_before):
        problems.append(f"file descriptors still open: {remaining}")
    if threads:
        problems.append(f"threads still running: {sorted(thread.name for thread in threads)}")
    if leftovers := sorted(path.name for path in temp.iterdir()):
        problems.append(f"TMPDIR entries still present: {leftovers}")
    if roots := sorted(map(str, LIVE_ENVIRONMENT_ROOTS)):
        LIVE_ENVIRONMENT_ROOTS.clear()
        problems.append(f"MCP environment roots still present: {roots}")
    if problems:
        pytest.fail("\n".join(problems), pytrace=False)


def _raw_skips(path):
    """Line numbers of direct `pytest.skip(...)` calls in one test module."""
    tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    return [
        node.lineno
        for node in ast.walk(tree)
        if isinstance(node, ast.Call)
        and isinstance(node.func, ast.Attribute)
        and node.func.attr == "skip"
        and isinstance(node.func.value, ast.Name)
        and node.func.value.id == "pytest"
    ]


def pytest_collection_modifyitems(config, items):
    """Every case selects one tier, and host skips leave a receipt through `skip_on_host`."""
    problems = [item.nodeid for item in items if not any(item.get_closest_marker(tier) for tier in TIERS)]
    problems = [f"{nodeid}: no tier marker ({', '.join(TIERS)})" for nodeid in problems]
    for path in sorted({item.path for item in items}):
        if path.name not in FENCED_PY_TESTS and (lines := _raw_skips(path)):
            problems += [f"{path.name}:{line}: use `skip_on_host` or `skipif`, not pytest.skip" for line in lines]
    if problems:
        raise pytest.UsageError("test collection guard:\n" + "\n".join(problems))


def _checkout_entries(root):
    """Checkout paths a run could add: git's status entries (ignored directories collapsed) and `.beam/`."""
    status = subprocess.run(
        ["git", "status", "--porcelain=v1", "-z", "--ignored=matching", "--untracked-files=all"],
        cwd=root,
        capture_output=True,
        check=True,
        timeout=30,
    ).stdout
    entries = {entry[3:].decode(errors="replace") for entry in status.split(b"\0") if entry}
    entries.update(str(path.relative_to(root)) for path in (root / ".beam").rglob("*"))
    # Bytecode caches belong to the interpreter, not to any case.
    return {entry for entry in entries if "__pycache__" not in entry.split("/")}


def pytest_sessionstart(session):
    session.stash[CHECKOUT_BEFORE] = _checkout_entries(REPO_ROOT)


def pytest_sessionfinish(session):
    before = session.stash.get(CHECKOUT_BEFORE, None)
    if before is None:
        return
    if added := sorted(_checkout_entries(REPO_ROOT) - before):
        reporter = session.config.pluginmanager.get_plugin("terminalreporter")
        reporter.write_line(
            "checkout guard: the run added checkout paths; cases must write only under their own roots:\n  "
            + "\n  ".join(added),
            red=True,
        )
        session.exitstatus = pytest.ExitCode.TESTS_FAILED


CHECKOUT_BEFORE = pytest.StashKey[set]()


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
