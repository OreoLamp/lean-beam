# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import pytest

from beam_test.test_env import require_unoptimized_python


def pytest_configure():
    try:
        require_unoptimized_python()
    except SystemExit as error:
        pytest.exit(str(error), returncode=2)
