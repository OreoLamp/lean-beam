# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Fixtures for the frozen modules, on `beam_test.legacy`; deleted with the modules by T3-1."""

import os

import pytest
from beam_test import REPO_ROOT
from beam_test.legacy import admit_pinned_sdk, prepare_execution_environment
from beam_test.sdk import REPO_TOOLCHAIN_MARKER, exe, read_selector


@pytest.fixture
def checkout_binary():
    def binary(name):
        path = REPO_ROOT / ".lake/build/bin" / exe(name)
        if not path.is_file() or not os.access(path, os.X_OK):
            pytest.fail(f"missing checkout build product {path}; run `lake build beamTestProducts`", pytrace=False)
        return path

    return binary


@pytest.fixture(scope="session")
def repo_sdk():
    try:
        return admit_pinned_sdk(read_selector(REPO_ROOT, REPO_TOOLCHAIN_MARKER))
    except SystemExit as error:
        pytest.fail(str(error), pytrace=False)


@pytest.fixture
def execution_env(tmp_path):
    return prepare_execution_environment(tmp_path / "env")
