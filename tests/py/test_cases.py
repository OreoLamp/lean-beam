# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The pytest half of the case model: derived levels and needs, selection, outcomes and records."""

import json
import os

import pytest
from beam_test import prerequisites
from beam_test.prerequisites import Need

pytest_plugins = ["pytester"]

TESTS = """
import pytest


@pytest.fixture
def indirect(spawn):
    return spawn


def test_inprocess():
    pass


def test_process_by_fixture(spawn):
    pass


def test_process_transitively(indirect):
    pass


def test_installed(installation):
    pass


def test_needs_zip(zip):
    pass


def test_in_case_need(filesystem_root_discovery):
    filesystem_root_discovery("the host's filesystem root is not inspectable")


@pytest.mark.on("windows")
def test_windows_only():
    pass


@pytest.mark.known_bug("R25")
def test_reproduces_bug():
    assert False


@pytest.mark.known_bug("R26")
def test_bug_fixed():
    pass


def test_stray_skip():
    pytest.skip("not declared")


@pytest.fixture
def skipping():
    pytest.skip("skipped while setting up")


def test_stray_setup_skip(skipping):
    pass
"""


def run(pytester, *options, subprocess=False):
    # Stand-ins: level derivation reads fixture names, and these tests start nothing.
    pytester.makeconftest(
        "import pytest\n\n@pytest.fixture\ndef spawn():\n    return None\n\n"
        "@pytest.fixture\ndef installation():\n    return None\n"
    )
    pytester.makepyfile(test_subject=TESTS)
    report = pytester.path / "report.jsonl"
    runpytest = pytester.runpytest_subprocess if subprocess else pytester.runpytest_inprocess
    result = runpytest("-p", "beam_test.cases", "-p", "no:cacheprovider", "--beam-report", str(report), *options)
    records = [json.loads(line) for line in report.read_text().splitlines()] if report.exists() else []
    return result, {record["id"].split("::")[1]: record for record in records}


def test_levels_and_needs_come_from_fixtures(pytester):
    _, records = run(pytester, "--beam-unavailable", "")
    facts = {name: (record["level"], record["needs"]) for name, record in records.items()}
    assert facts["test_inprocess"] == ("inprocess", [])
    assert facts["test_process_by_fixture"] == ("process", [])
    assert facts["test_process_transitively"] == ("process", [])
    assert facts["test_installed"] == ("installed", [])
    assert facts["test_needs_zip"] == ("inprocess", ["zip"])
    assert facts["test_in_case_need"] == ("inprocess", ["filesystem-root-discovery"])
    assert ("test_windows_only" in records) == (os.name == "nt")


def test_outcomes_are_pass_fail_host_skip_or_known_bug(pytester):
    result, records = run(pytester, "--beam-unavailable", "zip")
    outcomes = {name: record["outcome"] for name, record in records.items()}
    assert outcomes["test_inprocess"] == "pass"
    assert outcomes["test_needs_zip"] == "host-skip"
    assert outcomes["test_in_case_need"] == "host-skip"
    assert outcomes["test_reproduces_bug"] == "known-bug"
    assert records["test_reproduces_bug"]["bug"] == "R25"
    # A known bug that passes, and a skip with no declared need in any phase, are failures.
    assert outcomes["test_bug_fixed"] == "fail" and "no longer reproduces" in records["test_bug_fixed"]["detail"]
    assert outcomes["test_stray_skip"] == "fail"
    assert outcomes["test_stray_setup_skip"] == "fail"
    result.assert_outcomes(passed=4, failed=2, skipped=3, errors=1)


def test_under_xdist_the_controller_records_every_test_once_despite_a_worker_crash(pytester, spawn):
    """*Catches* workers writing their own records: one that dies takes its records with it, and
    workers appending to one report together can split lines."""
    pytester.makepyfile(test_crash="import os\n\n\ndef test_dies():\n    os._exit(3)\n")
    result, records = run(pytester, "--beam-unavailable", "zip", "-p", "xdist", "-n", "2", subprocess=True)
    lines = (pytester.path / "report.jsonl").read_text().splitlines()
    assert len(lines) == len(records)
    expected = {"test_inprocess", "test_process_by_fixture", "test_process_transitively", "test_installed"}
    expected |= {"test_needs_zip", "test_in_case_need", "test_reproduces_bug", "test_bug_fixed"}
    expected |= {"test_stray_skip", "test_stray_setup_skip", "test_dies"} | (
        {"test_windows_only"} if os.name == "nt" else set()
    )
    assert set(records) == expected
    assert (records["test_dies"]["outcome"], records["test_dies"]["level"]) == ("fail", "inprocess")
    assert records["test_process_transitively"]["level"] == "process"
    assert records["test_reproduces_bug"]["outcome"] == "known-bug"
    assert result.ret == pytest.ExitCode.TESTS_FAILED


def test_selection_by_level_needs_and_platform(pytester):
    _, records = run(pytester, "--beam-levels", "inprocess", "--beam-needs", "", "--beam-unavailable", "")
    assert set(records) == {
        "test_inprocess",
        "test_reproduces_bug",
        "test_bug_fixed",
        "test_stray_skip",
        "test_stray_setup_skip",
    }


def test_unknown_selection_values_are_usage_errors(pytester):
    result, _ = run(pytester, "--beam-needs", "teleporter")
    assert result.ret == pytest.ExitCode.USAGE_ERROR
    assert "unknown value(s) ['teleporter']" in result.stderr.str()


def test_a_standalone_run_fails_when_a_required_need_is_unavailable(pytester, monkeypatch):
    """*Catches* a standalone session that host-skips what `beam-test` treats as a run failure."""
    monkeypatch.setitem(prerequisites.NEEDS, "loopback", Need("IPv4 TCP", lambda _scratch: "blocked here", True))
    pytester.makepyfile("def test_listens(loopback):\n    pass\n")
    result = pytester.runpytest_inprocess("-p", "beam_test.cases", "-p", "no:cacheprovider")
    assert result.ret == pytest.ExitCode.USAGE_ERROR
    assert "required need(s) unavailable: loopback: blocked here" in result.stderr.str()
