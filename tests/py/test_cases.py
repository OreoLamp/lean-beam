# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The pytest half of the case model: derived levels and needs, selection, outcomes and records."""

import json
import os

import pytest
from beam_test import prerequisites
from beam_test.cases import platform_matches
from beam_test.prerequisites import Need

pytest_plugins = ["pytester"]

# `ELSEWHERE` is a platform this host is not, so its test is deselected on every host.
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


@pytest.mark.on("ELSEWHERE")
def test_elsewhere_only():
    pass


@pytest.mark.known_bug("R25", "assert False")
def test_reproduces_bug():
    assert False


@pytest.mark.known_bug("R26", "assert False")
def test_bug_fixed():
    pass


@pytest.mark.known_bug("R27", "the known failure")
def test_bug_fails_otherwise():
    raise RuntimeError("an unrelated failure")


@pytest.mark.known_bug("R28", "the known failure")
def test_bug_skips():
    pytest.skip("not the bug")


@pytest.mark.known_bug("R29", "the known failure")
def test_bug_with_failed_cleanup():
    from beam_test.cleanup import cleanup_on_exit

    def cleanup():
        raise RuntimeError("cleanup failed after the known failure")

    with cleanup_on_exit(cleanup):
        raise AssertionError("the known failure")


def test_undeclared_host_skip():
    from beam_test.prerequisites import HostSkip

    raise HostSkip("zip", "not declared by this test")


def test_stray_skip():
    pytest.skip("not declared")


@pytest.fixture
def skipping():
    pytest.skip("skipped while setting up")


def test_stray_setup_skip(skipping):
    pass
""".replace("ELSEWHERE", "posix" if os.name == "nt" else "windows")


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
    _, records = run(pytester, "--beam-unavailable", "{}")
    facts = {name: (record["level"], record["needs"]) for name, record in records.items()}
    assert facts["test_inprocess"] == ("inprocess", [])
    assert facts["test_process_by_fixture"] == ("process", [])
    assert facts["test_process_transitively"] == ("process", [])
    assert facts["test_installed"] == ("installed", [])
    assert facts["test_needs_zip"] == ("inprocess", ["zip"])
    assert facts["test_in_case_need"] == ("inprocess", ["filesystem-root-discovery"])
    assert "test_elsewhere_only" not in records


def test_outcomes_are_pass_fail_host_skip_or_known_bug(pytester):
    result, records = run(pytester, "--beam-unavailable", '{"zip": "install `zip`"}')
    outcomes = {name: record["outcome"] for name, record in records.items()}
    assert outcomes["test_inprocess"] == "pass"
    assert outcomes["test_needs_zip"] == "host-skip"
    assert records["test_needs_zip"]["detail"] == "zip: install `zip`"
    assert outcomes["test_in_case_need"] == "host-skip"
    assert outcomes["test_reproduces_bug"] == "known-bug"
    assert records["test_reproduces_bug"]["bug"] == "R25"
    assert records["test_reproduces_bug"]["detail"].startswith("R25: AssertionError: assert False")
    # A known bug that passes or fails another way, a skip with no declared need in any phase, and
    # a host skip naming an undeclared need are failures.
    assert outcomes["test_bug_fixed"] == "fail" and "no longer reproduces" in records["test_bug_fixed"]["detail"]
    assert outcomes["test_bug_fails_otherwise"] == "fail"
    assert "R27 expects a failure containing 'the known failure'" in records["test_bug_fails_otherwise"]["detail"]
    assert "an unrelated failure" in records["test_bug_fails_otherwise"]["detail"]
    assert outcomes["test_bug_skips"] == "fail"
    # The cleanup failure fails the test, even though its text also contains the expected failure.
    assert outcomes["test_bug_with_failed_cleanup"] == "fail"
    assert "R29 reproduced, but other failures came with it" in records["test_bug_with_failed_cleanup"]["detail"]
    assert outcomes["test_undeclared_host_skip"] == "fail"
    assert "'zip', which the test does not declare" in records["test_undeclared_host_skip"]["detail"]
    assert outcomes["test_stray_skip"] == "fail"
    assert outcomes["test_stray_setup_skip"] == "fail"
    result.assert_outcomes(passed=4, failed=6, skipped=3, errors=1)


def test_under_xdist_the_controller_records_every_test_once_despite_a_worker_crash(pytester, spawn):
    """*Catches* workers writing their own records: one that dies takes its records with it, and
    workers appending to one report together can split lines."""
    pytester.makepyfile(test_crash="import os\n\n\ndef test_dies():\n    os._exit(3)\n")
    result, records = run(
        pytester, "--beam-unavailable", '{"zip": "install `zip`"}', "-p", "xdist", "-n", "2", subprocess=True
    )
    lines = (pytester.path / "report.jsonl").read_text().splitlines()
    assert len(lines) == len(records)
    expected = {"test_inprocess", "test_process_by_fixture", "test_process_transitively", "test_installed"}
    expected |= {"test_needs_zip", "test_in_case_need", "test_reproduces_bug", "test_bug_fixed"}
    expected |= {
        "test_bug_fails_otherwise",
        "test_bug_skips",
        "test_bug_with_failed_cleanup",
        "test_undeclared_host_skip",
    }
    expected |= {"test_stray_skip", "test_stray_setup_skip", "test_dies"}
    assert set(records) == expected
    assert (records["test_dies"]["outcome"], records["test_dies"]["level"]) == ("fail", "inprocess")
    assert records["test_process_transitively"]["level"] == "process"
    assert records["test_reproduces_bug"]["outcome"] == "known-bug"
    assert result.ret == pytest.ExitCode.TESTS_FAILED


def test_selection_by_level_needs_and_platform(pytester):
    _, records = run(pytester, "--beam-levels", "inprocess", "--beam-needs", "", "--beam-unavailable", "{}")
    assert set(records) == {
        "test_inprocess",
        "test_reproduces_bug",
        "test_bug_fixed",
        "test_bug_fails_otherwise",
        "test_bug_skips",
        "test_bug_with_failed_cleanup",
        "test_undeclared_host_skip",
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


def test_a_known_bug_names_the_failure_it_expects(pytester):
    pytester.makepyfile('import pytest\n\n@pytest.mark.known_bug("R25")\ndef test_vague():\n    assert False\n')
    result = pytester.runpytest_inprocess("-p", "beam_test.cases", "-p", "no:cacheprovider")
    assert result.ret == pytest.ExitCode.USAGE_ERROR
    assert "names one Track 2 ID and the failure it expects" in result.stderr.str()


def test_a_known_bug_limited_to_another_platform_is_no_bug_here(pytester):
    """*Catches* a platform-limited bug applied everywhere, which would hide a failure on platforms the
    bug does not affect, or ignored on its own platform."""
    here, elsewhere = ("windows", "posix") if os.name == "nt" else ("posix", "windows")
    pytester.makepyfile(
        test_subject=f"""import pytest

@pytest.mark.known_bug("R30", "assert False", on="{here}")
def test_here():
    assert False

@pytest.mark.known_bug("R31", "assert False", on="{elsewhere}")
def test_elsewhere_fails():
    assert False

@pytest.mark.known_bug("R32", "assert False", on="{elsewhere}")
def test_elsewhere_passes():
    pass
"""
    )
    report = pytester.path / "report.jsonl"
    pytester.runpytest_inprocess("-p", "beam_test.cases", "-p", "no:cacheprovider", "--beam-report", str(report))
    records = {json.loads(line)["id"].split("::")[1]: json.loads(line) for line in report.read_text().splitlines()}
    outcomes = {name: record["outcome"] for name, record in records.items()}
    assert outcomes == {"test_here": "known-bug", "test_elsewhere_fails": "fail", "test_elsewhere_passes": "pass"}
    assert records["test_here"]["bug"] == "R30" and "bug" not in records["test_elsewhere_passes"]


def test_a_known_bug_names_a_known_platform(pytester):
    pytester.makepyfile('import pytest\n\n@pytest.mark.known_bug("R25", "x", on="plan9")\ndef test_t():\n    pass\n')
    result = pytester.runpytest_inprocess("-p", "beam_test.cases", "-p", "no:cacheprovider")
    assert result.ret == pytest.ExitCode.USAGE_ERROR
    assert "unknown known_bug platform 'plan9'" in result.stderr.str()


_STAGED_CLI = """import pytest

@pytest.fixture
def installed_runtime():
    pass

"""


def test_a_platform_fixture_limits_its_tests_and_their_own_on_narrows_it(pytester):
    """*Catches* a fixture's platform limit that is ignored, or that widens a test's own `on`."""
    pytester.makepyfile(
        test_subject=_STAGED_CLI
        + """def test_plain(installed_runtime):
    pass

@pytest.mark.on("linux")
def test_linux(installed_runtime):
    pass

@pytest.mark.on("linux", "windows")
def test_linux_or_windows(installed_runtime):
    pass
"""
    )
    report = pytester.path / "report.jsonl"
    pytester.runpytest_inprocess("-p", "beam_test.cases", "-p", "no:cacheprovider", "--beam-report", str(report))
    ran = {json.loads(line)["id"].split("::")[1] for line in report.read_text().splitlines()}
    posix, linux = platform_matches("posix"), platform_matches("linux")
    expected = {"test_plain": posix, "test_linux": linux, "test_linux_or_windows": linux}
    assert ran == {name for name, runs in expected.items() if runs}


def test_a_module_on_and_a_test_on_both_hold(pytester):
    """*Catches* stacked `on` marks that widen each other: a module's `posix` and a test's `linux`
    running the test on macOS."""
    pytester.makepyfile(
        test_subject='import pytest\n\npytestmark = pytest.mark.on("posix")\n\n'
        '@pytest.mark.on("linux")\ndef test_linux():\n    pass\n\n'
        '@pytest.mark.on("macos", "windows")\ndef test_macos():\n    pass\n\n'
        "def test_posix():\n    pass\n"
    )
    report = pytester.path / "report.jsonl"
    pytester.runpytest_inprocess("-p", "beam_test.cases", "-p", "no:cacheprovider", "--beam-report", str(report))
    ran = {json.loads(line)["id"].split("::")[1] for line in report.read_text().splitlines()}
    expected = {
        "test_linux": platform_matches("linux"),
        "test_macos": platform_matches("macos"),
        "test_posix": platform_matches("posix"),
    }
    assert ran == {name for name, runs in expected.items() if runs}


def test_on_marks_without_a_common_platform_are_a_usage_error(pytester):
    pytester.makepyfile(
        test_subject='import pytest\n\npytestmark = pytest.mark.on("posix")\n\n'
        '@pytest.mark.on("windows")\ndef test_t():\n    pass\n'
    )
    result = pytester.runpytest_inprocess("-p", "beam_test.cases", "-p", "no:cacheprovider")
    assert result.ret == pytest.ExitCode.USAGE_ERROR
    assert "its `on` marks have no platform in common" in result.stderr.str()


def test_an_on_that_excludes_every_platform_of_its_fixture_is_a_usage_error(pytester):
    pytester.makepyfile(
        test_subject=_STAGED_CLI + '@pytest.mark.on("windows")\ndef test_t(installed_runtime):\n    pass\n'
    )
    result = pytester.runpytest_inprocess("-p", "beam_test.cases", "-p", "no:cacheprovider")
    assert result.ret == pytest.ExitCode.USAGE_ERROR
    assert "excludes every platform installed_runtime works on" in result.stderr.str()


def test_a_test_without_receipts_fails_and_a_collected_test_without_a_record_fails_the_session(pytester):
    """*Catches* a record initialized as passed before the test finished, and a session that exits 0
    although a collected test never ran."""
    pytester.makeconftest(
        """
import pytest
from _pytest.runner import call_and_report


@pytest.hookimpl(tryfirst=True)
def pytest_runtest_protocol(item, nextitem):
    if item.name == "test_lost":
        return True
    if item.name == "test_unfinished":
        item.ihook.pytest_runtest_logstart(nodeid=item.nodeid, location=item.location)
        call_and_report(item, "setup")
        return True
    return None
"""
    )
    pytester.makepyfile("def test_lost():\n    pass\n\n\ndef test_unfinished():\n    pass\n")
    report = pytester.path / "report.jsonl"
    result = pytester.runpytest_inprocess("-p", "beam_test.cases", "-p", "no:cacheprovider", "--beam-report", report)
    records = {json.loads(line)["id"].split("::")[1]: json.loads(line) for line in report.read_text().splitlines()}
    assert set(records) == {"test_unfinished"}
    assert (records["test_unfinished"]["outcome"], records["test_unfinished"]["detail"]) == (
        "fail",
        "no call or teardown receipt: the test did not finish",
    )
    assert result.ret == pytest.ExitCode.TESTS_FAILED
    result.stdout.fnmatch_lines(["*beam-records: 1 collected test(s) have no record, from *::test_lost"])
