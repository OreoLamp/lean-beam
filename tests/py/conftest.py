# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import shutil
import sys

import pytest

from beam_test.host_skips import host_skip
from beam_test.mcp_client import McpClient
from beam_test.test_env import require_unoptimized_python, startup_environment


def pytest_configure():
    try:
        require_unoptimized_python()
    except SystemExit as error:
        pytest.exit(str(error), returncode=2)


@pytest.fixture
def require_host_tool(capsys):
    def require(tool, case):
        if shutil.which(tool) is None:
            reason = f"install {tool} and put it on PATH"
            with capsys.disabled():
                host_skip(case, reason)
            pytest.skip(reason)
    return require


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
            [sys.executable, "-c", source + action], cwd=tmp_path, env=startup_environment(),
            timeout=timeout, **options,
        )
    return start
