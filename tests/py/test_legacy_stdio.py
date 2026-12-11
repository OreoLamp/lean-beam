# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The retiring `tests/test-mcp-stdio.py` workflows, run against the two-toolchain installation.

The script stays the owner of these MCP stdio scenarios until T1-3 moves them into `tests/py` and
deletes it with this module. Running it here gives the slow selection one staging owner: the
`toolchains` fixture, whose installation and SDK store the script receives explicitly.
"""

import sys

import pytest
from beam_test import REPO_ROOT
from beam_test.env import FORBID_HOST_SKIPS, case_environment, setting

# Generous: the restart workflow runs several full MCP lifecycles per toolchain.
TIMEOUT = 1800


# CI's representative macOS profile lowers the repetitions; both must be positive.
ITERATIONS = setting("BEAM_MCP_STDIO_ITERATIONS") or "4"
RESTART_CYCLES = setting("BEAM_MCP_STDIO_RESTART_CYCLES") or "3"


@pytest.mark.parametrize(
    "arguments",
    [
        pytest.param(["--iterations", ITERATIONS, "--restart-cycles", RESTART_CYCLES], id="lifecycle"),
        pytest.param(["--scenario", "multi-toolchain-workspaces"], id="multi-toolchain-workspaces"),
    ],
)
def test_mcp_stdio_workflow(toolchains, spawn, loopback, tmp_path, arguments):
    env = case_environment(
        tmp_path / "env",
        {
            "BEAM_TEST_INSTALLATION": toolchains.root,
            "ELAN_HOME": toolchains.elan_home,
            "BEAM_MCP_STDIO_SERVER_TRACE": "1",
            # The script's own host skips are invisible to the runner unless it refuses them.
            FORBID_HOST_SKIPS: setting(FORBID_HOST_SKIPS),
        },
    )
    command = [sys.executable, REPO_ROOT / "tests/test-mcp-stdio.py", *arguments, "--timeout", "60"]
    result = spawn.run(command, cwd=REPO_ROOT, env=env, timeout=TIMEOUT, scratch=env["TMPDIR"])
    assert result.returncode == 0, f"{result.stdout[-8000:]}\n{result.stderr[-8000:]}"
