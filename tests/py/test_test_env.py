# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Test the launch boundary using fake children, without a Beam installation."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

import pytest

from beam_test.test_env import (
    construction_environment,
    prepare_execution_environment,
    startup_environment,
)

pytestmark = pytest.mark.unit
ROOT = Path(__file__).resolve().parents[2]
READ_ENV = "import json, os; print(json.dumps(dict(os.environ)))"


def observe(env, program=READ_ENV):
    child = subprocess.run(
        [sys.executable, "-c", program], env=env, check=True, text=True,
        capture_output=True, timeout=10,
    )
    return json.loads(child.stdout)


def test_construction_keeps_platform_and_compiler_inputs():
    actual = observe(construction_environment({
        **startup_environment(),
        "ELAN_HOME": "/selected/sdk-store", "ELAN_TOOLCHAIN": "ambient-sdk",
        "CC": "/selected/cc", "CFLAGS": "-O2 -g", "LEAN_CC": "/other/compiler",
        "LAKE_CACHE_DIR": "/other/cache",
    }))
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
        key: str(outside) for key in (
            "HOME", "USERPROFILE", "APPDATA", "XDG_DATA_HOME", "TMPDIR", "LAKE_CACHE_DIR",
            "BEAM_INSTALL_ROOT", "BEAM_BIN_HOME", "BEAM_CLAUDE_MCP_CONFIG", "BEAM_SESSION_ROOT",
            "CODEX_HOME", "CLAUDE_CONFIG_DIR",
        )
    }
    polluted["BEAM_CLAUDE_MCP_CONFIG"] = str(sentinel)
    env = prepare_execution_environment(root, {**os.environ, **polluted})
    actual = observe(env, """
import os
from pathlib import Path
for key in ("BEAM_INSTALL_ROOT", "BEAM_BIN_HOME", "BEAM_SESSION_ROOT"):
    if key in os.environ:
        (Path(os.environ[key]) / "unexpected-write").write_text(key)
if "BEAM_CLAUDE_MCP_CONFIG" in os.environ:
    Path(os.environ["BEAM_CLAUDE_MCP_CONFIG"]).write_text("unexpected-write")
""" + READ_ENV)
    home = root / "home"
    for key in ("HOME", "USERPROFILE"):
        assert Path(actual[key]) == home
    for key in ("TMPDIR", "TMP", "TEMP"):
        assert Path(actual[key]) == root / "tmp"
    assert Path(actual["XDG_DATA_HOME"]) == home / ".local/share"
    assert Path(actual["APPDATA"]) == home / "AppData/Roaming"
    assert Path(actual["LAKE_CACHE_DIR"]) == root / "lake-cache"
    assert actual.keys().isdisjoint({
        "BEAM_INSTALL_ROOT", "BEAM_BIN_HOME", "BEAM_CLAUDE_MCP_CONFIG", "BEAM_SESSION_ROOT",
        "CODEX_HOME", "CLAUDE_CONFIG_DIR",
    })
    assert list(outside.iterdir()) == [sentinel]
    assert sentinel.read_text(encoding="utf-8") == "unchanged"


def test_explicit_case_overrides_are_applied_after_execution_defaults(tmp_path):
    actual = observe(prepare_execution_environment(
        tmp_path, {**os.environ, "BEAM_SESSION_ROOT": "/ambient", "LEAN_BEAM_MCP_TRACE": "0"},
        overrides={"BEAM_SESSION_ROOT": tmp_path / "sessions", "LEAN_BEAM_MCP_TRACE": "1",
                   "LAKE_CACHE_DIR": None},
    ))
    assert Path(actual["BEAM_SESSION_ROOT"]) == tmp_path / "sessions"
    assert actual["LEAN_BEAM_MCP_TRACE"] == "1"
    assert "LAKE_CACHE_DIR" not in actual


def test_ordinary_execution_ignores_ambient_trace_and_selectors(tmp_path):
    keys = {
        "LEAN_BEAM_MCP_TRACE", "LEAN_BEAM_BROKER_TRACE", "BEAM_MCP_SERVER_TRACE",
        "LEAN_BEAM_MCP_TEST_STATUS_DELAY_MS", "ELAN_TOOLCHAIN", "LEAN_PATH", "LEAN_SRC_PATH",
        "LEAN_SYSROOT", "LAKE_HOME", "CC",
    }
    actual = observe(prepare_execution_environment(
        tmp_path, {**os.environ, **dict.fromkeys(keys, "polluted")},
    ))
    assert actual.keys().isdisjoint(keys)


@pytest.mark.skipif(os.name != "posix" or not shutil.which("bash"), reason="legacy Bash adapter")
def test_shell_adapter_applies_policy_before_next_shell_starts(tmp_path):
    startup = tmp_path / "startup.bash"
    startup.write_text('export BEAM_BIN_HOME="/ran-startup"\nexport STARTUP_RAN=yes\n', encoding="utf-8")
    fixture = tmp_path / "owned '$HOME' path"
    result = subprocess.run(
        ["bash", "-ec", """
            source tests/lib/test-env.sh
            export BASH_ENV="$1" ENV="$1" PYTHONOPTIMIZE=1 PYTHONHOME=/invalid PYTHONPATH=/invalid
            export BEAM_BIN_HOME=/outside
            beam_test_configure_env execution "$2"
            bash -c 'exec "$@"' child "$3" -c "$4"
        """, "outer", startup, fixture, sys.executable, READ_ENV],
        cwd=ROOT, env=startup_environment(), check=True, capture_output=True, text=True, timeout=10,
    )
    actual = json.loads(result.stdout)
    assert Path(actual["HOME"]) == fixture / "home"
    assert actual.keys().isdisjoint({
        "BASH_ENV", "ENV", "PYTHONOPTIMIZE", "PYTHONHOME", "PYTHONPATH",
        "BEAM_BIN_HOME", "STARTUP_RAN",
    })


LEGACY_RUNNER = """
import json, os, sys, tempfile
sys.path.insert(0, sys.argv[1])
from beam_test.test_env import prepare_legacy_python
prepare_legacy_python(sys.argv[2])
print(json.dumps({"env": dict(os.environ), "tempdir": tempfile.gettempdir()}))
"""


def run_legacy_runner(phase, env):
    child = subprocess.run(
        [sys.executable, "-c", LEGACY_RUNNER, str(ROOT / "tests"), phase], env=env,
        check=True, capture_output=True, text=True, timeout=10,
    )
    return json.loads(child.stdout)


def test_direct_legacy_runner_owns_a_root_and_removes_it(tmp_path):
    ambient = {**startup_environment(), "HOME": str(tmp_path / "ambient home"),
               "BEAM_SESSION_ROOT": str(tmp_path / "sessions"), "LEAN_BEAM_MCP_TRACE": "1"}
    ambient.pop("BEAM_TEST_ENV_ROOT", None)
    observed = run_legacy_runner("execution", ambient)
    env = observed["env"]
    root = Path(env["BEAM_TEST_ENV_ROOT"])
    assert root.name.startswith("beam-test-env-")
    assert Path(env["HOME"]) == root / "home"
    assert Path(observed["tempdir"]) == root / "tmp"
    assert env.keys().isdisjoint({"BEAM_SESSION_ROOT", "LEAN_BEAM_MCP_TRACE"})
    assert not root.exists(), "the direct runner's owned root outlived the runner"


def test_legacy_runner_under_an_aggregate_keeps_its_owner(tmp_path):
    parent = prepare_execution_environment(tmp_path / "aggregate", startup_environment())
    observed = run_legacy_runner("construction", parent)["env"]
    assert observed["BEAM_TEST_ENV_ROOT"] == str(tmp_path / "aggregate")
    assert Path(observed["HOME"]) == tmp_path / "aggregate/home"


@pytest.mark.parametrize(("flags", "extra_env"), [
    (["-O"], {}),
    ([], {"PYTHONOPTIMIZE": "1"}),
])
def test_direct_legacy_guard_rejects_optimized_python(flags, extra_env):
    child = subprocess.run(
        [sys.executable, *flags, ROOT / "tests/test-session-remedies.py"],
        env={**startup_environment(), **extra_env},
        capture_output=True, text=True, timeout=10,
    )
    assert child.returncode != 0
    assert "Beam tests require Python assertions" in child.stderr
