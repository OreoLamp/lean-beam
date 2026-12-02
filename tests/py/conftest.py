# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import shutil

import pytest

from beam_test.host_skips import host_skip
from beam_test.test_env import require_unoptimized_python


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
