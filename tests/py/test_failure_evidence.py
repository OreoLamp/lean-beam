# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""A test keeps its scratch only if one of its phases failed: a failed run's kept scratch is its
failures' evidence, not every test's workspace."""

pytest_plugins = ["pytester"]

TESTS = """
import pytest

@pytest.fixture
def written(tmp_path):
    (tmp_path / "scenario.log").write_bytes(b"scenario")
    return tmp_path

@pytest.fixture
def broken_setup(written):
    raise RuntimeError("setup failed")

@pytest.fixture
def unsettled(written):
    yield
    assert False, "owner did not settle"

def test_passes(written):
    pass

def test_fails(written):
    assert False

def test_setup_fails(broken_setup):
    pass

def test_teardown_fails(unsettled):
    pass

@pytest.mark.known_bug("R25", "stale")
def test_known_bug(written):
    raise AssertionError("stale result")

def test_host_skip(written, zip):
    pass
"""


def test_only_a_test_with_a_failed_phase_keeps_its_scratch(pytester):
    pytester.makepyfile(test_subject=TESTS)
    base = pytester.path / "base"
    result = pytester.runpytest_inprocess(
        "-p",
        "beam_test.cases",
        "-p",
        "no:cacheprovider",
        "--basetemp",
        str(base),
        "--beam-unavailable",
        '{"zip": "absent"}',
    )
    result.assert_outcomes(passed=2, failed=1, errors=2, skipped=2)
    kept = {path.name for path in base.iterdir() if not path.is_symlink() and (path / "scenario.log").is_file()}
    assert kept == {"test_fails0", "test_setup_fails0", "test_teardown_fails0"}
