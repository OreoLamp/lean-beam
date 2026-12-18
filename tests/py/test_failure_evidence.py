# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""A test keeps its scratch only if one of its phases failed: a failed run's kept scratch is its
failures' evidence, not every test's workspace."""

import pytest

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


def _run(pytester, subject):
    pytester.makepyfile(test_subject=subject)
    base = pytester.path / "base"
    result = pytester.runpytest_inprocess("-p", "beam_test.cases", "-p", "no:cacheprovider", "--basetemp", str(base))
    return result, base / "test_t0"


def test_a_passing_test_leaves_no_read_only_scratch(pytester):
    """*Catches* removal that leaves read-only files behind, as Windows refuses to delete them."""
    result, scratch = _run(
        pytester,
        "import os, stat\n\ndef test_t(tmp_path):\n"
        "    (tmp_path / 'built').write_bytes(b'x')\n"
        "    os.chmod(tmp_path / 'built', stat.S_IREAD)\n",
    )
    result.assert_outcomes(passed=1)
    assert not scratch.exists(), sorted(scratch.iterdir())


def test_a_passing_pytester_test_leaves_no_scratch(pytester):
    """*Catches* removal that sees only `tmp_path`: `pytester` keeps its own directory apart from it."""
    result, scratch = _run(
        pytester, "pytest_plugins = ['pytester']\n\ndef test_t(pytester):\n    pytester.makefile('.txt', made='x')\n"
    )
    result.assert_outcomes(passed=1)
    assert not scratch.exists(), sorted(scratch.iterdir())


@pytest.mark.on("posix")
def test_a_passing_test_whose_scratch_resists_removal_fails(pytester):
    """*Catches* a scratch removal failure that is ignored, leaving the scratch unseen."""
    result, scratch = _run(
        pytester,
        "import os\n\ndef test_t(tmp_path):\n"
        "    (tmp_path / 'locked').mkdir()\n"
        "    (tmp_path / 'locked' / 'held').write_bytes(b'x')\n"
        "    os.chmod(tmp_path / 'locked', 0o500)\n",
    )
    try:
        result.assert_outcomes(passed=1, errors=1)
        assert "the test's scratch could not be removed" in result.stdout.str()
    finally:
        (scratch / "locked").chmod(0o700)
