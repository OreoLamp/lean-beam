#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""MCP discovery must not resolve an unused runtime at application startup."""

import shutil
import subprocess
import tempfile
from pathlib import Path

from beam_test.fixture_files import link_for_test
from beam_test.installation_fixture import EXE, stage
from beam_test.mcp_protocol import MCP_MODERN_PROTOCOL_VERSION
from beam_test.mcp_scenarios import expect_result, launch_mcp_client, with_modern_metadata
from beam_test.test_env import prepare_execution_environment, prepare_legacy_python

if __name__ == "__main__":
    prepare_legacy_python()


def check_discovery(executable, directory):
    missing = directory / "missing"
    overrides = {"BEAM_HOME": missing}
    with launch_mcp_client(
        [executable], cwd=directory, timeout=15, extra_env=overrides, label="discovery without runtime admission"
    ) as client:
        request = client.send_request("server/discover", with_modern_metadata())
        client.close_input()
        result = expect_result(client.read_response(request))
        versions = result.get("supportedVersions") if isinstance(result, dict) else None
        assert isinstance(versions, list) and all(isinstance(version, str) for version in versions), result
        assert MCP_MODERN_PROTOCOL_VERSION in versions, result
        client.finish()
        assert not client.notifications, f"discovery emitted extra messages: {client.notifications}"

    env = prepare_execution_environment(directory, overrides=overrides)
    for flag in ["--lean-cmd", "--lean-plugin", "--beam-cli"]:
        result = subprocess.run(
            [executable, flag, str(missing / "component")],
            capture_output=True,
            text=True,
            encoding="utf-8",
            env=env,
            cwd=directory,
            timeout=15,
        )
        assert result.returncode != 0 and "unexpected" in result.stderr, result
    assert not missing.exists(), "discovery created runtime state"


def main():
    with tempfile.TemporaryDirectory(prefix="beam-mcp-application-") as temporary:
        directory = Path(temporary).resolve()
        source = directory / "source"
        stage(source)
        frontend = Path("libexec") / ("lean-beam-mcp" + EXE)
        source_executable = source / frontend
        source_links = source_executable.stat().st_nlink
        assert source_links == 1, (source_executable, source_links)
        contents = source_executable.read_bytes()
        cache = directory / "cache/artifacts/mcp"
        for state in ["fresh", "simulated-cache-linked"]:
            if state == "simulated-cache-linked":
                # Model a cache-first inode, without running Lake's cache save/restore cycle.
                cache.parent.mkdir(parents=True)
                shutil.copy2(source_executable, cache)
                source_executable.unlink()
                if not link_for_test(cache, source_executable, "mcp-application-cache-linked-input"):
                    continue
                source_links = source_executable.stat().st_nlink
                assert source_links == 2, (state, source_executable, source_links)
            application = directory / state
            # Like construction, give the frontend and its private libraries independent files.
            # Darwin can otherwise resolve @loader_path against an executable's cache alias.
            shutil.copytree(source, application, ignore=shutil.ignore_patterns("runtimes"))
            executable = application / frontend
            assert not executable.samefile(source_executable), (state, executable, source_executable)
            application_links = executable.stat().st_nlink
            assert application_links == 1, (state, executable, application_links)
            # Discovery must work even when this application's installation cannot be admitted.
            (application / "manifest.json").unlink()
            check_discovery(executable, directory)
            assert not (application / "manifest.json").exists(), "discovery created an installation record"
            assert not (application / "runtimes").exists(), "discovery created target runtimes"
            assert source_executable.read_bytes() == contents, "application mutated its input"
            if state == "simulated-cache-linked":
                assert cache.read_bytes() == contents, "application mutated the cached input"
            print(f"MCP discovery without runtime admission passed: {state} input", flush=True)


if __name__ == "__main__":
    main()
