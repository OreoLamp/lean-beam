# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""A failed case's packet is copied to a new directory under the evidence root, never over existing files."""

import pytest
from beam_test.fixture_files import sha256_file

pytestmark = pytest.mark.unit
pytest_plugins = ["pytester"]

CASE = """
import pytest
from beam_test.fixture_files import sha256_file

@pytest.fixture
def owner():
    yield
    assert {settles}, "owner did not settle"

def test_case(owner, failure_evidence):
    (failure_evidence / "scenario.log").write_bytes(b"scenario\\x00bytes")
    assert {passes}
"""


def run_case(pytester, monkeypatch, root, *, passes, settles=True):
    monkeypatch.setenv("BEAM_TEST_EVIDENCE_ROOT", str(root))
    pytester.makeini("[pytest]\n")
    pytester.makepyfile(CASE.format(passes=passes, settles=settles))
    return pytester.runpytest_inprocess("-p", "beam_test.evidence", "-p", "no:cacheprovider")


def snapshot(root):
    return {path.relative_to(root): sha256_file(path) if path.is_file() else None for path in sorted(root.rglob("*"))}


def test_a_failed_case_adds_one_new_packet_beside_existing_content(pytester, monkeypatch, tmp_path):
    root = tmp_path / "home"
    (root / "test_case-existing").mkdir(parents=True)
    (root / "test_case-existing/scenario.log").write_bytes(b"older packet")
    (root / "notes.txt").write_bytes(b"unrelated\x00bytes")
    entries, before = set(root.iterdir()), snapshot(root)
    result = run_case(pytester, monkeypatch, root, passes=False)
    result.assert_outcomes(failed=1)
    (packet,) = set(root.iterdir()) - entries
    assert packet.name.startswith("test_case-") and packet.name != "test_case-existing", packet
    assert (packet / "scenario.log").read_bytes() == b"scenario\x00bytes"
    assert f"failure evidence copied to {packet}" in result.stderr.str()
    assert {path: digest for path, digest in snapshot(root).items() if path.parts[0] != packet.name} == before


def test_a_copy_failure_keeps_the_case_failure_and_its_packet(pytester, monkeypatch, tmp_path):
    root = tmp_path / "not-a-directory"
    root.write_bytes(b"existing file")
    result = run_case(pytester, monkeypatch, root, passes=False)
    result.assert_outcomes(failed=1)
    stderr = result.stderr.str()
    assert f"could not copy failure evidence to {root}" in stderr, stderr
    packet = stderr.rsplit("; it remains at ", 1)[1].split()[0]
    assert (pytester.path / packet / "scenario.log").read_bytes() == b"scenario\x00bytes"
    assert root.read_bytes() == b"existing file"


def test_a_passing_case_exports_nothing(pytester, monkeypatch, tmp_path):
    root = tmp_path / "evidence-root"
    result = run_case(pytester, monkeypatch, root, passes=True)
    result.assert_outcomes(passed=1)
    assert not root.exists()


def test_a_failed_teardown_exports_the_packet(pytester, monkeypatch, tmp_path):
    """Another fixture's cleanup fails after the call passed, as an unsettled owner would."""
    root = tmp_path / "evidence-root"
    result = run_case(pytester, monkeypatch, root, passes=True, settles=False)
    result.assert_outcomes(passed=1, errors=1)
    (packet,) = root.iterdir()
    assert (packet / "scenario.log").read_bytes() == b"scenario\x00bytes"
