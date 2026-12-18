# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The environment policy children see, checked over explicit host environments."""

import os
from pathlib import Path

import pytest
from beam_test.env import build_environment, case_environment, owned_paths, selected_elan_home, startup_environment

HOST = {
    "PATH": "/usr/bin",
    "LANG": "en_US.UTF-8",
    "HOME": "/home/developer",
    "CC": "host-cc",
    "BEAM_NATIVE_SYSTEM_INCLUDE_DIRS": '["C:/sdk/include"]',
    "BEAM_SESSION_ROOT": "/home/developer/sessions",
    "LEAN_PATH": "/elsewhere",
    "LEAN_BEAM_MCP_TRACE": "1",
    "PYTHONPATH": "/invalid",
    "LD_PRELOAD": "/injected.so",
    "GIT_DIR": "/home/developer/repo/.git",
    "BEAM_TEST_CASE_MARKER": "case-1",
}


def test_children_get_only_allowlisted_host_variables(tmp_path):
    env = case_environment(tmp_path, source=HOST)
    assert env["PATH"] == "/usr/bin" and env["LANG"] == "en_US.UTF-8"
    assert env["BEAM_TEST_CASE_MARKER"] == "case-1"
    # Cases build Beam too, which needs the Windows header selection.
    assert env["BEAM_NATIVE_SYSTEM_INCLUDE_DIRS"] == '["C:/sdk/include"]'
    for leaked in (
        "CC",
        "BEAM_SESSION_ROOT",
        "LEAN_PATH",
        "LEAN_BEAM_MCP_TRACE",
        "PYTHONPATH",
        "LD_PRELOAD",
        "GIT_DIR",
    ):
        assert leaked not in env, leaked


def test_construction_also_keeps_the_hosts_compiler(tmp_path):
    env = build_environment(tmp_path, source=HOST)
    assert env["CC"] == "host-cc"
    assert "BEAM_SESSION_ROOT" not in env and "LD_PRELOAD" not in env


def test_writable_locations_are_owned_and_created(tmp_path):
    env = case_environment(tmp_path, source=HOST)
    for key, path in owned_paths(tmp_path).items():
        assert env[key] == path
    assert Path(env["HOME"]) == tmp_path / "home"
    assert all(Path(env[key]).is_dir() for key in ("HOME", "TMPDIR", "XDG_RUNTIME_DIR", "LAKE_CACHE_DIR"))
    assert env["LAKE_ARTIFACT_CACHE"] == "false"


def test_builds_use_lakes_own_cache_and_cases_an_owned_empty_one(tmp_path):
    """*Catches* a construction environment that hands Beam's own build an empty Lake cache, which
    copies every artifact into scratch, and a case environment that shares the host's cache."""
    build = build_environment(tmp_path / "build", source=HOST)
    assert "LAKE_CACHE_DIR" not in build and build["LAKE_ARTIFACT_CACHE"] == "false"
    assert Path(build["HOME"]).is_dir() and not (tmp_path / "build/lake-cache").exists()
    case = case_environment(tmp_path / "case", source=HOST)
    assert case["LAKE_CACHE_DIR"] == str(tmp_path / "case/lake-cache")


def test_explicit_settings_apply_last_and_none_removes(tmp_path):
    env = case_environment(
        tmp_path, {"BEAM_SESSION_ROOT": tmp_path / "sessions", "LAKE_ARTIFACT_CACHE": None}, source=HOST
    )
    assert env["BEAM_SESSION_ROOT"] == str(tmp_path / "sessions")
    assert "LAKE_ARTIFACT_CACHE" not in env


def test_owned_root_must_be_absolute():
    with pytest.raises(ValueError, match="absolute"):
        owned_paths(Path("relative"))


def test_sdk_store_is_found_before_home_is_replaced(tmp_path):
    (tmp_path / ".elan").mkdir()
    assert selected_elan_home({"HOME": str(tmp_path), "USERPROFILE": str(tmp_path)}) == (tmp_path / ".elan").resolve()
    explicit = tmp_path / "store"
    assert selected_elan_home({"ELAN_HOME": str(explicit)}) == explicit.resolve()
    assert case_environment(tmp_path / "case", source={"ELAN_HOME": str(explicit)})["ELAN_HOME"] == str(
        explicit.resolve()
    )
    assert selected_elan_home({"HOME": str(tmp_path / "none")}) is None


def test_launch_boundary_drops_startup_injection_but_keeps_the_rest():
    env = startup_environment({**HOST, "BASH_ENV": "/rc", "UV_PROJECT": "/other", "PYTEST_ADDOPTS": "-p evil"})
    assert env.keys().isdisjoint({"BASH_ENV", "UV_PROJECT", "PYTEST_ADDOPTS", "PYTHONPATH", "GIT_DIR"})
    assert env["BEAM_SESSION_ROOT"] == HOST["BEAM_SESSION_ROOT"]
    assert env["GIT_CONFIG_GLOBAL"] == os.devnull


def test_git_fixture_cannot_redirect_repository_or_index(tmp_path, spawn):
    source, fixture = tmp_path / "source", tmp_path / "fixture"
    clean = case_environment(tmp_path / "clean")
    for repo in (source, fixture):
        assert spawn.run(["git", "init", "-q", repo], env=clean, timeout=10).returncode == 0
    foreign_index = tmp_path / "foreign-index"
    env = case_environment(
        tmp_path / "case",
        source={
            **clean,
            "GIT_DIR": str(source / ".git"),
            "GIT_WORK_TREE": str(source),
            "GIT_INDEX_FILE": str(foreign_index),
        },
    )
    (fixture / "fixture.txt").write_text("fixture bytes", encoding="utf-8")
    assert spawn.run(["git", "-C", fixture, "add", "fixture.txt"], env=env, timeout=10).returncode == 0
    listed = spawn.run(["git", "-C", fixture, "ls-files"], env=clean, timeout=10)
    assert listed.stdout.splitlines() == ["fixture.txt"]
    assert not (source / ".git/index").exists() and not foreign_index.exists()
