#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""MCP discovery must not resolve an unused runtime at application startup."""

import json
import shutil
import subprocess
import tempfile
from pathlib import Path

from beam_test.fixture_files import link_for_test
from beam_test.installation_fixture import EXE, stage
from beam_test.json_wire import decode_json
from beam_test.mcp_protocol import MCP_MODERN_PROTOCOL_VERSION
from beam_test.mcp_scenarios import (
    expect_error_code,
    expect_result,
    launch_mcp_client,
    require_modern_result_envelope,
    with_modern_metadata,
)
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


def raw_reply_frames(executable, directory, data, label):
    missing = directory / "missing"
    env = prepare_execution_environment(directory, overrides={"BEAM_HOME": missing})
    result = subprocess.run(
        [executable], input=data, capture_output=True, env=env, cwd=directory, timeout=15, check=False
    )
    assert result.returncode == 0 and not result.stderr, (label, result.returncode, result.stderr)
    assert not missing.exists(), f"{label} created runtime state"
    assert result.stdout.endswith(b"\n"), (label, result.stdout)
    frames = result.stdout.splitlines(keepends=True)
    assert all(frame.endswith(b"\n") for frame in frames), (label, frames)
    return frames


def check_raw_framing(executable, directory):
    discover = (
        b'{"jsonrpc":"2.0","id":%s,"method":"server/discover","params":{"_meta":{'
        b'"io.modelcontextprotocol/protocolVersion":"%s","io.modelcontextprotocol/clientCapabilities":{}}}}'
    )
    initialize = b'{"jsonrpc":"2.0","id":%s,"method":"initialize","params":null}'
    version = MCP_MODERN_PROTOCOL_VERSION.encode("ascii")

    # Each worker-free request settles before the reader takes the next line. The final request
    # lacks a terminator. Closing stdin and draining stdout to EOF exposes missing or extra replies.
    rows = [
        ("LF", discover % (b'"lf"', version) + b"\n", "lf", None, None),
        ("CRLF", discover % (b'"crlf"', version) + b"\r\n", "crlf", None, None),
        (
            "invalid envelope with a usable ID",
            b'{"jsonrpc":"1.0","id":"invalid-envelope","method":"server/discover"}\n',
            "invalid-envelope",
            -32600,
            'jsonrpc="2.0"',
        ),
        (
            "duplicate member",
            b'{"jsonrpc":"2.0","id":"duplicate","method":"server/discover","params":{},"params":{}}\n',
            None,
            -32700,
            "duplicate object key",
        ),
        ("blank line", b"\n", None, -32700, "unexpected end of input"),
        ("after blank line", discover % (b'"after-blank"', version) + b"\n", "after-blank", None, None),
        (
            "fractional request ID",
            b'{"jsonrpc":"2.0","id":1.5,"method":"server/discover"}\n',
            None,
            -32600,
            "request id must be a string or integer",
        ),
        ("after fractional ID", discover % (b'"after-fraction"', version) + b"\n", "after-fraction", None, None),
        (
            "complete EOF tail",
            initialize % b'"eof-tail"',
            "eof-tail",
            -32602,
            "initialize params must be an object, got null",
        ),
    ]
    frames = raw_reply_frames(executable, directory, b"".join(row[1] for row in rows), "raw framing")
    assert len(frames) == len(rows), ("one reply per framing row", frames)
    for (label, _, expected_id, code, message_part), frame in zip(rows, frames, strict=True):
        response = decode_json(frame)
        assert response.get("jsonrpc") == "2.0" and "id" in response and response["id"] == expected_id, (
            label,
            response,
        )
        if code is None:
            result = expect_result(response)
            require_modern_result_envelope(result, label)
            assert MCP_MODERN_PROTOCOL_VERSION in result.get("supportedVersions", []), (label, response)
        else:
            assert message_part in expect_error_code(response, code)["message"], (label, response)

    # Equivalent numeric IDs must not collide in this test. Each spelling gets its own process.
    for spelling in (b"1.0", b"1e0"):
        label = f"reply ID spelling for {spelling.decode('ascii')}"
        frames = raw_reply_frames(executable, directory, initialize % spelling + b"\n", label)
        assert len(frames) == 1, (label, frames)
        (frame,) = frames
        response = decode_json(frame)
        assert response.get("jsonrpc") == "2.0", (label, response)
        assert expect_error_code(response, -32602)["message"] == "initialize params must be an object, got null", (
            label,
            response,
        )
        # Preserve numeric tokens so 1.0, 1e0, and a quoted "1" cannot satisfy the byte-level oracle.
        wire_response = json.loads(frame, parse_int=number_lexeme, parse_float=number_lexeme)
        assert wire_response.get("id") == ("1",), (label, frame)


def number_lexeme(token):
    return (token,)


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
            if state == "fresh":
                check_raw_framing(executable, directory)
            assert not (application / "manifest.json").exists(), "discovery created an installation record"
            assert not (application / "runtimes").exists(), "discovery created target runtimes"
            assert source_executable.read_bytes() == contents, "application mutated its input"
            if state == "simulated-cache-linked":
                assert cache.read_bytes() == contents, "application mutated the cached input"
            print(f"MCP discovery without runtime admission passed: {state} input", flush=True)


if __name__ == "__main__":
    main()
