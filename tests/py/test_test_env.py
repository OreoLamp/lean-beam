# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Test the launch boundary using fake children, without a Beam installation."""

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest
from beam_test import REPO_ROOT
from beam_test.fixture_files import write_stub_command
from beam_test.test_env import (
    construction_environment,
    prepare_construction_environment,
    prepare_execution_environment,
    startup_environment,
)

pytestmark = pytest.mark.unit
READ_ENV = "import json, os; print(json.dumps(dict(os.environ)))"


def observe(env, program=READ_ENV):
    child = subprocess.run(
        [sys.executable, "-c", program], env=env, check=True, text=True, capture_output=True, timeout=10
    )
    return json.loads(child.stdout)


def test_construction_keeps_platform_and_compiler_inputs():
    actual = observe(
        construction_environment(
            {
                **startup_environment(),
                "ELAN_HOME": "/selected/sdk-store",
                "ELAN_TOOLCHAIN": "ambient-sdk",
                "CC": "/selected/cc",
                "CFLAGS": "-O2 -g",
                "LEAN_CC": "/other/compiler",
                "LAKE_CACHE_DIR": "/other/cache",
            }
        )
    )
    assert actual["ELAN_HOME"] == "/selected/sdk-store"
    assert actual["CC"] == "/selected/cc"
    assert actual["CFLAGS"] == "-O2 -g"
    assert actual["LAKE_ARTIFACT_CACHE"] == "false"
    assert actual.keys().isdisjoint({"ELAN_TOOLCHAIN", "LEAN_CC", "LAKE_CACHE_DIR"})


def test_execution_uses_owned_destinations(tmp_path):
    outside = tmp_path / "do not use"
    outside.mkdir()
    sentinel = outside / "sentinel"
    sentinel.write_text("unchanged", encoding="utf-8")
    root = tmp_path / "fixture with spaces"
    polluted = {
        key: str(outside)
        for key in (
            "HOME",
            "USERPROFILE",
            "APPDATA",
            "XDG_DATA_HOME",
            "TMPDIR",
            "LAKE_CACHE_DIR",
            "BEAM_INSTALL_ROOT",
            "BEAM_BIN_HOME",
            "BEAM_CLAUDE_MCP_CONFIG",
            "BEAM_SESSION_ROOT",
            "CODEX_HOME",
            "CLAUDE_CONFIG_DIR",
        )
    }
    polluted["BEAM_CLAUDE_MCP_CONFIG"] = str(sentinel)
    env = prepare_execution_environment(root, {**os.environ, **polluted})
    actual = observe(
        env,
        """
import os
from pathlib import Path
for key in ("BEAM_INSTALL_ROOT", "BEAM_BIN_HOME", "BEAM_SESSION_ROOT"):
    if key in os.environ:
        (Path(os.environ[key]) / "unexpected-write").write_text(key)
if "BEAM_CLAUDE_MCP_CONFIG" in os.environ:
    Path(os.environ["BEAM_CLAUDE_MCP_CONFIG"]).write_text("unexpected-write")
"""
        + READ_ENV,
    )
    home = root / "home"
    for key in ("HOME", "USERPROFILE"):
        assert Path(actual[key]) == home
    for key in ("TMPDIR", "TMP", "TEMP"):
        assert Path(actual[key]) == root / "tmp"
    assert Path(actual["XDG_DATA_HOME"]) == home / ".local/share"
    assert Path(actual["APPDATA"]) == home / "AppData/Roaming"
    assert Path(actual["LAKE_CACHE_DIR"]) == root / "lake-cache"
    assert actual.keys().isdisjoint(
        {
            "BEAM_INSTALL_ROOT",
            "BEAM_BIN_HOME",
            "BEAM_CLAUDE_MCP_CONFIG",
            "BEAM_SESSION_ROOT",
            "CODEX_HOME",
            "CLAUDE_CONFIG_DIR",
        }
    )
    assert list(outside.iterdir()) == [sentinel]
    assert sentinel.read_text(encoding="utf-8") == "unchanged"


def test_explicit_case_overrides_are_applied_after_execution_defaults(tmp_path):
    actual = observe(
        prepare_execution_environment(
            tmp_path,
            {**os.environ, "BEAM_SESSION_ROOT": "/ambient", "LEAN_BEAM_MCP_TRACE": "0"},
            overrides={
                "BEAM_SESSION_ROOT": tmp_path / "sessions",
                "LEAN_BEAM_MCP_TRACE": "1",
                "LAKE_CACHE_DIR": None,
                "LD_LIBRARY_PATH": tmp_path / "qualification-libraries",
            },
        )
    )
    assert Path(actual["BEAM_SESSION_ROOT"]) == tmp_path / "sessions"
    assert actual["LEAN_BEAM_MCP_TRACE"] == "1"
    assert Path(actual["LD_LIBRARY_PATH"]) == tmp_path / "qualification-libraries"
    assert "LAKE_CACHE_DIR" not in actual


def test_ordinary_execution_ignores_ambient_trace_and_selectors(tmp_path):
    keys = {
        "LEAN_BEAM_MCP_TRACE",
        "LEAN_BEAM_BROKER_TRACE",
        "BEAM_MCP_SERVER_TRACE",
        "LEAN_BEAM_MCP_TEST_STATUS_DELAY_MS",
        "ELAN_TOOLCHAIN",
        "LEAN_PATH",
        "LEAN_SRC_PATH",
        "LEAN_SYSROOT",
        "LAKE_HOME",
        "CC",
    }
    actual = observe(prepare_execution_environment(tmp_path, {**os.environ, **dict.fromkeys(keys, "polluted")}))
    assert actual.keys().isdisjoint(keys)


def test_execution_strips_loader_overrides_from_the_actual_child(tmp_path):
    loader_keys = {
        "LD_LIBRARY_PATH",
        "LD_PRELOAD",
        "LD_AUDIT",
        "DYLD_LIBRARY_PATH",
        "DYLD_FALLBACK_LIBRARY_PATH",
        "DYLD_INSERT_LIBRARIES",
        "DYLD_FRAMEWORK_PATH",
    }
    source = {**os.environ, **dict.fromkeys(loader_keys, "/poisoned/loader")}
    actual = observe(prepare_execution_environment(tmp_path, source))
    assert actual.keys().isdisjoint(loader_keys)
    assert actual["PATH"] == source["PATH"]


@pytest.mark.skipif(os.name != "posix", reason="legacy Bash adapter")
def test_shell_adapter_applies_policy_before_next_shell_starts(tmp_path, require_host_tool):
    require_host_tool("bash", "shell-environment-adapter")
    startup = tmp_path / "startup.bash"
    startup.write_text('export BEAM_BIN_HOME="/ran-startup"\nexport STARTUP_RAN=yes\n', encoding="utf-8")
    fixture = tmp_path / "owned '$HOME' α\npath\\c\\n"
    result = subprocess.run(
        [
            "bash",
            "-ec",
            """
            source tests/lib/test-env.sh
            export BASH_ENV="$1" ENV="$1" PYTHONOPTIMIZE=1 PYTHONHOME=/invalid PYTHONPATH=/invalid
            export BEAM_BIN_HOME=/outside SHELLOPTS BASHOPTS
            beam_test_configure_env execution "$2"
            bash -c 'exec "$@"' child "$3" -c "$4"
        """,
            "outer",
            startup,
            fixture,
            sys.executable,
            READ_ENV,
        ],
        cwd=REPO_ROOT,
        env=startup_environment(),
        check=True,
        capture_output=True,
        text=True,
        timeout=10,
    )
    actual = json.loads(result.stdout)
    assert Path(actual["HOME"]) == fixture / "home"
    assert actual.keys().isdisjoint(
        {
            "BASH_ENV",
            "ENV",
            "SHELLOPTS",
            "BASHOPTS",
            "PYTHONOPTIMIZE",
            "PYTHONHOME",
            "PYTHONPATH",
            "BEAM_BIN_HOME",
            "STARTUP_RAN",
        }
    )


@pytest.mark.skipif(os.name != "posix", reason="legacy Bash adapter")
def test_shell_adapter_requires_successful_policy_exit(tmp_path, require_host_tool):
    require_host_tool("bash", "shell-environment-adapter")
    write_stub_command(tmp_path, "python3", "import sys\nprint('done')\nsys.exit(23)\n")
    env = startup_environment()
    env["PATH"] = str(tmp_path) + os.pathsep + env["PATH"]
    result = subprocess.run(
        ["bash", "-ec", ". tests/lib/test-env.sh; beam_test_configure_env startup; echo continued"],
        cwd=REPO_ROOT,
        env=env,
        capture_output=True,
        check=False,
        timeout=10,
    )
    assert result.returncode == 23 and result.stdout == b""


LEGACY_RUNNER = """
import json, os, sys, tempfile
from unittest.mock import patch
sys.path.insert(0, sys.argv[1])
from beam_test.test_env import legacy_python_environment
with legacy_python_environment(sys.argv[2], overrides=json.loads(sys.argv[3])):
    print(json.dumps({"env": dict(os.environ), "tempdir": tempfile.gettempdir()}))
    if len(sys.argv) > 4:
        patch("shutil.rmtree", side_effect=OSError("fixture removal refused")).start()
"""


def run_legacy_runner(phase, env, overrides=None):
    child = subprocess.run(
        [sys.executable, "-c", LEGACY_RUNNER, str(REPO_ROOT / "tests"), phase, json.dumps(overrides)],
        env=env,
        check=True,
        capture_output=True,
        text=True,
        timeout=10,
    )
    return json.loads(child.stdout)


def test_direct_legacy_runner_owns_a_root_and_removes_it(tmp_path):
    ambient = {
        **startup_environment(),
        "HOME": str(tmp_path / "ambient home"),
        "BEAM_SESSION_ROOT": str(tmp_path / "sessions"),
        "LEAN_BEAM_MCP_TRACE": "1",
    }
    ambient.pop("BEAM_TEST_ENV_ROOT", None)
    observed = run_legacy_runner("execution", ambient)
    env = observed["env"]
    root = Path(env["BEAM_TEST_ENV_ROOT"])
    assert root.name.startswith("beam-test-env-")
    assert Path(env["HOME"]) == root / "home"
    assert Path(observed["tempdir"]) == root / "tmp"
    assert env.keys().isdisjoint({"BEAM_SESSION_ROOT", "LEAN_BEAM_MCP_TRACE"})
    assert not root.exists(), "the direct runner's owned root outlived the runner"


def test_legacy_runner_fails_if_its_root_cannot_be_removed(tmp_path):
    child = subprocess.run(
        [sys.executable, "-c", LEGACY_RUNNER, str(REPO_ROOT / "tests"), "execution", "null", "refuse-cleanup"],
        env=dict(startup_environment(), TMPDIR=str(tmp_path)),
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert child.returncode != 0
    assert "fixture removal refused" in child.stderr


def test_stale_owner_marker_does_not_bypass_isolation(tmp_path):
    ambient = dict(
        startup_environment(),
        BEAM_TEST_ENV_ROOT=str(tmp_path / "missing"),
        HOME=str(tmp_path / "outside"),
        BEAM_SESSION_ROOT=str(tmp_path / "sessions"),
    )
    env = run_legacy_runner("execution", ambient)["env"]
    assert Path(env["HOME"]) != tmp_path / "outside"
    assert "BEAM_SESSION_ROOT" not in env
    assert not (tmp_path / "missing").exists()


def test_execution_leaf_normalizes_construction_environment(tmp_path):
    parent = prepare_construction_environment(
        tmp_path / "aggregate", overrides={"CC": "construction-compiler", "LEAN_BEAM_MCP_TRACE": "1"}
    )
    env = run_legacy_runner("execution", parent)["env"]
    assert Path(env["BEAM_TEST_ENV_ROOT"]).parent == tmp_path / "aggregate/tmp"
    assert env.keys().isdisjoint({"CC", "LEAN_BEAM_MCP_TRACE"})


def test_leaf_can_explicitly_share_the_parent_session_root(tmp_path):
    parent = prepare_execution_environment(tmp_path / "aggregate")
    sessions = str(tmp_path / "aggregate/sessions")
    env = run_legacy_runner("execution", parent, {"BEAM_SESSION_ROOT": sessions})["env"]
    assert env["BEAM_SESSION_ROOT"] == sessions


def test_git_fixture_cannot_redirect_repository_or_index(tmp_path, require_host_tool):
    require_host_tool("git", "git-fixture-isolation")
    source, fixture = tmp_path / "source", tmp_path / "fixture"
    clean = startup_environment()
    for repo in (source, fixture):
        subprocess.run(["git", "init", "-q", repo], env=clean, check=True, timeout=10)
    foreign_index = tmp_path / "foreign-index"
    env = prepare_execution_environment(
        tmp_path / "environment",
        {**clean, "GIT_DIR": str(source / ".git"), "GIT_WORK_TREE": str(source), "GIT_INDEX_FILE": str(foreign_index)},
    )
    (fixture / "fixture.txt").write_text("fixture bytes", encoding="utf-8")
    subprocess.run(["git", "-C", fixture, "add", "fixture.txt"], env=env, check=True, timeout=10)
    result = subprocess.run(
        ["git", "-C", fixture, "ls-files"], env=clean, check=True, text=True, capture_output=True, timeout=10
    )
    assert result.stdout.splitlines() == ["fixture.txt"]
    assert not (source / ".git/index").exists()
    assert not foreign_index.exists()


@pytest.mark.parametrize(("flags", "extra_env"), [(["-O"], {}), ([], {"PYTHONOPTIMIZE": "1"})])
def test_direct_legacy_guard_rejects_optimized_python(tmp_path, flags, extra_env):
    legacy = tmp_path / "legacy.py"
    legacy.write_text(
        f"import sys\nsys.path.insert(0, {str(REPO_ROOT / 'tests')!r})\n"
        "from beam_test.test_env import prepare_legacy_python\nprepare_legacy_python()\n",
        encoding="utf-8",
    )
    child = subprocess.run(
        [sys.executable, *flags, legacy],
        env={**startup_environment(), **extra_env},
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert child.returncode != 0
    assert "Beam tests require Python assertions" in child.stderr
