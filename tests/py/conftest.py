# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import sys

import pytest

# Show plain asserts' operands inside harness helpers, not only in test modules.
pytest.register_assert_rewrite("beam_test")

from beam_test.env import require_unoptimized_python, startup_environment  # noqa: E402 - after rewrite registration
from beam_test.mcp import Client  # noqa: E402

# Levels, needs and records; process, leak and cleanliness guards; staged installations; evidence;
# the CLI fixture binary.
pytest_plugins = [
    "beam_test.cases",
    "beam_test.guards",
    "beam_test.installation",
    "beam_test.evidence",
    "beam_test.cli_fixture",
]


def pytest_configure():
    try:
        require_unoptimized_python()
    except SystemExit as error:
        pytest.exit(str(error), returncode=2)


@pytest.fixture
def mcp_child(tmp_path, spawn):
    """Start a scripted Python MCP peer whose actions follow a one-line `reply()` helper."""

    def start(action, *, timeout=3, **options):
        source = """
import json, os, subprocess, sys, time
from pathlib import Path

def reply():
    request = json.loads(sys.stdin.readline())
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": "reply"}), flush=True)
"""
        return Client(
            [sys.executable, "-c", source + action], cwd=tmp_path, env=startup_environment(), timeout=timeout, **options
        )

    return start
