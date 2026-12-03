# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import os
import subprocess
import sys
from pathlib import Path

import pytest

pytestmark = pytest.mark.unit
REPORTER = Path(__file__).resolve().parents[1] / "beam_test/host_skips.py"


@pytest.mark.parametrize(
    "flags, expected",
    [
        ({}, "host skip fixture: unavailable"),
        ({"CI": "true"}, "host skip forbidden: fixture: unavailable"),
        ({"GITHUB_ACTIONS": "true"}, "host skip forbidden: fixture: unavailable"),
        ({"BEAM_TEST_FORBID_HOST_SKIPS": "1"}, "host skip forbidden: fixture: unavailable"),
    ],
)
def test_host_skip_is_visible_and_fatal_in_strict_mode(flags, expected):
    env = {
        key: value
        for key, value in os.environ.items()
        if key not in {"CI", "GITHUB_ACTIONS", "BEAM_TEST_FORBID_HOST_SKIPS"}
    }
    result = subprocess.run(
        [sys.executable, "-E", REPORTER, "fixture", "unavailable"],
        env={**env, **flags},
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert result.stderr.strip() == expected
    assert result.returncode == (1 if flags else 0)
