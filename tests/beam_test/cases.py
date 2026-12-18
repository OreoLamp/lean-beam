# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The pytest half of the case model shared with `beam-test-engine` (see `BeamTest/Case.lean`).

A test's facts come from what it already says:

* **Level** is derived from the fixtures it requests, transitively. `spawn` and `products` (process
  launches and checkout build products) make it `process`; `installation` makes it `installed`;
  `toolchains` makes it `multitoolchain`; anything else is `inprocess`. The `guards` plugin fails an
  `inprocess` test that starts a process anyway.
* **Needs** are the need fixtures it requests, named after the needs table in `prerequisites`
  (`filesystem_root_discovery` declares `filesystem-root-discovery`). A run-level need fixture ends
  the test as `host-skip` when the need is unavailable; an in-case need fixture returns the
  function that does so once the test observes it.
* **Platform**: `@pytest.mark.on("posix")`. Other platforms neither run nor report the test. Each
  `on` narrows the others, so a module's and a test's both hold. A fixture can also limit them (see
  `_PLATFORM_FIXTURES`); a test's own `on` narrows that further.
* **Known bug**: `@pytest.mark.known_bug("R25", "expected message")`. The test must fail in its call
  with an error whose text contains the expected message; passing, or failing any other way, fails
  the run. `known_bug("R25", "expected message", on="windows")` limits the bug to one platform;
  elsewhere the test must pass.
* **Scratch**: a test keeps its scratch (`tmp_path`, and `pytester`'s directory, which is apart
  from it) only if one of its phases failed, setup and fixture
  teardown included; a test that passed, was a host skip or reproduced its known bug leaves none,
  and fails its teardown if its scratch cannot be removed.
  A failed run's kept scratch is then its failures' evidence.

Each test produces one record, written as a JSON line to `--beam-report`. A record passes only with
receipts for the test's call and teardown, and a session in which a collected test has no record
fails.
"""

from __future__ import annotations

import json
import os
import sys

import pytest

from .prerequisites import NEEDS, HostSkip, unavailable
from .scratch import remove_scratch

LEVELS = ("pure", "inprocess", "process", "installed", "multitoolchain")
PLATFORMS = ("posix", "linux", "macos", "windows")
# Fixtures that raise a test above `inprocess`; `installation` and `toolchains` live in `installation`.
_LEVEL_FIXTURES = {
    "spawn": "process",
    "products": "process",
    "installation": "installed",
    "toolchains": "multitoolchain",
}


# Fixtures that work on some platforms only, and the platforms they work on.
_PLATFORM_FIXTURES = {
    # A staged installation's CLI is the installer's POSIX launcher; the Windows installer (T3-1)
    # is what stages a native `lean-beam.exe`. Both staged installations admit that CLI.
    "installed_runtime": ("posix",),
    "toolchains": ("posix",),
}
# The platforms each platform name covers.
_COVERS = {"posix": {"posix", "linux", "macos"}, "linux": {"linux"}, "macos": {"macos"}, "windows": {"windows"}}


def _covered(platforms):
    return set().union(*(_COVERS[platform] for platform in platforms))


def _fixture_name(need):
    return need.replace("-", "_")


_NEED_FIXTURES = {_fixture_name(need): need for need in NEEDS if need != "lean-worker"}
_FACTS = pytest.StashKey[dict]()
_FAILED = pytest.StashKey[bool]()
_UNAVAILABLE = pytest.StashKey[dict]()


def platform_matches(name):
    return {
        "posix": os.name == "posix",
        "linux": sys.platform == "linux",
        "macos": sys.platform == "darwin",
        "windows": os.name == "nt",
    }[name]


def facts(item):
    """The level, needs, platforms and known bug of a collected test."""
    names = set(item.fixturenames)
    level = max(
        (_LEVEL_FIXTURES[name] for name in names if name in _LEVEL_FIXTURES), key=LEVELS.index, default="inprocess"
    )
    needs = sorted(need for name, need in _NEED_FIXTURES.items() if name in names)
    marks = [marker.args for marker in item.iter_markers("on")]
    platforms = [platform for mark in marks for platform in mark]
    if unknown := sorted(set(platforms) - set(PLATFORMS)):
        raise pytest.UsageError(f"{item.nodeid}: unknown platform(s) {unknown}; expected {list(PLATFORMS)}")
    platforms = list(
        dict.fromkeys(platform for platform in platforms if all(platform in _covered(mark) for mark in marks))
    )
    if marks and not platforms:
        raise pytest.UsageError(f"{item.nodeid}: its `on` marks have no platform in common: {marks}")
    for name in sorted(names & _PLATFORM_FIXTURES.keys()):
        limit = _PLATFORM_FIXTURES[name]
        covered = _covered(limit)
        platforms = [platform for platform in platforms or limit if platform in covered]
        if not platforms:
            raise pytest.UsageError(f"{item.nodeid}: `on` excludes every platform {name} works on: {list(limit)}")
    bugs = list(item.iter_markers("known_bug"))
    if len(bugs) > 1 or any(
        len(bug.args) != 2 or not all(isinstance(arg, str) and arg for arg in bug.args) or set(bug.kwargs) - {"on"}
        for bug in bugs
    ):
        raise pytest.UsageError(f"{item.nodeid}: `known_bug` names one Track 2 ID and the failure it expects")
    scope = bugs[0].kwargs.get("on") if bugs else None
    if scope is not None and scope not in PLATFORMS:
        raise pytest.UsageError(
            f"{item.nodeid}: unknown known_bug platform {scope!r}; expected one of {list(PLATFORMS)}"
        )
    # A bug limited to another platform is no bug here: the test must pass.
    bug = bugs[0].args if bugs and (scope is None or platform_matches(scope)) else None
    return {"level": level, "needs": needs, "platforms": platforms, "bug": bug}


def _list_option(value):
    return None if value in (None, "all") else [part for part in value.split(",") if part]


def pytest_addoption(parser):
    group = parser.getgroup("beam", "Beam case selection and records")
    group.addoption("--beam-levels", metavar="L,...", help="run only these levels (default: all)")
    group.addoption("--beam-needs", metavar="N,...", help="run only tests whose needs are among these (default: all)")
    group.addoption(
        "--beam-unavailable", metavar="JSON", help="needs the runner found unavailable: a JSON object of need to why"
    )
    group.addoption("--beam-report", metavar="FILE", help="write one JSON record per test")
    group.addoption("--beam-list", metavar="FILE", help="with --collect-only, write each selected test's facts")


def pytest_configure(config):
    config.addinivalue_line("markers", "on(*platforms): run only on these platforms (posix, linux, macos, windows)")
    config.addinivalue_line(
        "markers",
        "known_bug(id, failure, on=platform): a Track 2 bug this test reproduces, failing with `failure` in "
        "its error, on `platform` only if given; passing or another failure fails the run",
    )
    config.pluginmanager.register(_Recorder(), "beam-records")


def pytest_collection_modifyitems(config, items):
    levels = _list_option(config.getoption("--beam-levels"))
    allowed = _list_option(config.getoption("--beam-needs"))
    for option, values, known in (("--beam-levels", levels, LEVELS), ("--beam-needs", allowed, NEEDS)):
        if values is not None and (unknown := sorted(set(values) - set(known))):
            raise pytest.UsageError(f"{option}: unknown value(s) {unknown}")
    kept, deselected = [], []
    for item in items:
        item.stash[_FACTS] = found = facts(item)
        selected = (
            (not found["platforms"] or any(platform_matches(platform) for platform in found["platforms"]))
            and (levels is None or found["level"] in levels)
            and (allowed is None or set(found["needs"]) <= set(allowed))
        )
        (kept if selected else deselected).append(item)
    if deselected:
        config.hook.pytest_deselected(items=deselected)
        items[:] = kept
    if under_runner(config):
        config.stash[_UNAVAILABLE] = json.loads(config.getoption("--beam-unavailable"))
        return
    if config.getoption("--beam-list"):
        # A listing runs nothing, so it checks no needs.
        config.stash[_UNAVAILABLE] = {}
        return
    # A standalone run checks the needs its selection declares, once; a required one fails it.
    selected_needs = {need for item in items for need in item.stash[_FACTS]["needs"]}
    found = unavailable(selected_needs, config._tmp_path_factory.getbasetemp())
    if required := [f"{need}: {reason}" for need, reason in found.items() if NEEDS[need].required]:
        raise pytest.UsageError("required need(s) unavailable: " + "; ".join(required))
    config.stash[_UNAVAILABLE] = found


def under_runner(config):
    """Whether `beam-test` started this session; it then owns needs checks and run-level backstops."""
    return config.getoption("--beam-unavailable") is not None


def _need_fixture(need):
    in_case = NEEDS[need].check is None

    @pytest.fixture(name=_fixture_name(need))
    def fixture(request):
        if reason := request.config.stash[_UNAVAILABLE].get(need):
            raise HostSkip(need, reason)
        if in_case:

            def skip(reason):
                raise HostSkip(need, reason)

            return skip
        return None

    fixture.__doc__ = f"Declare the `{need}` need: {NEEDS[need].meaning}."
    return fixture


for _need in _NEED_FIXTURES.values():
    globals()[f"_need_{_fixture_name(_need)}"] = _need_fixture(_need)


@pytest.hookimpl(wrapper=True)
def pytest_runtest_makereport(item, call):
    report = yield
    found = item.stash.get(_FACTS, None)
    if found is None:
        return report
    # Carried with the report, so a pytest-xdist controller can record a test it never collected.
    report.beam_case = _describe(item)
    bug = found["bug"]
    error = call.excinfo.exconly() if call.excinfo is not None else ""
    if call.excinfo is not None and call.excinfo.errisinstance(HostSkip):
        if call.excinfo.value.need in found["needs"]:
            report.outcome = "skipped"
            report.longrepr = (str(item.path), item.location[1] or 0, f"host-skip {call.excinfo.value}")
            report.beam_outcome = ("host-skip", str(call.excinfo.value))
        else:
            report.longrepr = f"host skip names need {call.excinfo.value.need!r}, which the test does not declare"
    elif report.skipped:
        # Lint bans every other skip; one that happens anyway, in any phase, is not a pass.
        report.outcome = "failed"
        report.longrepr = f"skipped without a declared need: {report.longrepr}"
    elif bug and report.when == "call":
        ident, expected = bug
        # Matched at its source: the raised exception alone. Its notes are failures added later,
        # such as each cleanup `run_cleanup` saw fail, and a known bug must be the only failure.
        value = call.excinfo.value if call.excinfo is not None else None
        source = f"{type(value).__name__}: {value}"
        notes = getattr(value, "__notes__", None)
        if report.failed and expected in source and not notes:
            report.beam_outcome = ("known-bug", f"{ident}: {source}")
            report.outcome = "skipped"
            report.longrepr = (str(item.path), item.location[1] or 0, f"known-bug {ident}")
        elif report.failed and expected in source:
            report.beam_outcome = ("fail", f"{ident} reproduced, but other failures came with it: {error}"[:2000])
        elif report.failed:
            report.beam_outcome = ("fail", f"{ident} expects a failure containing {expected!r}; got: {error}"[:2000])
        else:
            report.outcome = "failed"
            report.longrepr = f"{ident} no longer reproduces; remove the `known_bug` marker"
    if report.failed:
        item.stash[_FAILED] = True
    elif report.when == "teardown" and not item.stash.get(_FAILED, False):
        try:
            for path in _own_scratch(item.funcargs or {}):
                remove_scratch(path)
        except OSError as error:
            report.outcome = "failed"
            report.longrepr = f"the test's scratch could not be removed: {error}"
    return report


def _own_scratch(funcargs):
    """The directories a test owns: its `tmp_path`, and `pytester`'s, which is not inside it."""
    if (path := funcargs.get("tmp_path")) is not None:
        yield path
    if (pytester := funcargs.get("pytester")) is not None:
        yield pytester.path


def _summary(report):
    text = report.longreprtext.strip().splitlines()
    return (f"{report.when}: " + (text[-1] if text else "failed"))[:2000]


def _describe(item):
    found = item.stash[_FACTS]
    line = {"engine": "pytest", "id": item.nodeid, "level": found["level"], "needs": found["needs"]}
    if found["bug"]:
        line["bug"] = found["bug"][0]
    return line


def pytest_collection_finish(session):
    if path := session.config.getoption("--beam-list"):
        with open(path, "a", encoding="utf-8") as listing:
            for item in session.items:
                listing.write(json.dumps(_describe(item), sort_keys=True) + "\n")


class _Recorder:
    """One record per test of this session, by node ID; written to `--beam-report` at the end.

    A test passes only with a passed call and a teardown receipt. Under pytest-xdist only the
    controller writes: it sees every worker's reports, including the one xdist makes for a test whose
    worker crashed. That report carries no facts, so its record says so. A collected test without
    any record fails the session, naming the first.
    """

    def __init__(self):
        self.records: dict[str, dict] = {}
        self.collected: dict[str, None] = {}

    def pytest_collection_finish(self, session):
        self.collected.update(dict.fromkeys(item.nodeid for item in session.items))

    @pytest.hookimpl(optionalhook=True)
    def pytest_xdist_node_collection_finished(self, node, ids):
        self.collected.update(dict.fromkeys(ids))

    def pytest_runtest_logreport(self, report):
        record = self.records.setdefault(
            report.nodeid, {"case": None, "outcome": None, "detail": "", "seconds": 0.0, "teardown": False}
        )
        record["case"] = getattr(report, "beam_case", None) or record["case"]
        record["seconds"] += report.duration
        record["teardown"] |= report.when == "teardown"
        if outcome := getattr(report, "beam_outcome", None):
            if record["outcome"] in (None, "pass", "known-bug"):
                record["outcome"], record["detail"] = outcome
        elif report.failed and record["outcome"] != "fail":
            record["outcome"], record["detail"] = "fail", _summary(report)
        elif report.when == "call" and report.passed and record["outcome"] is None:
            record["outcome"] = "pass"

    def pytest_sessionfinish(self, session):
        path = session.config.getoption("--beam-report")
        if not path or hasattr(session.config, "workerinput"):
            return
        with open(path, "a", encoding="utf-8") as report:
            for nodeid, record in self.records.items():
                case = record["case"] or {"engine": "pytest", "id": nodeid, "level": "unknown", "needs": []}
                outcome, detail = record["outcome"], record["detail"]
                if outcome != "fail" and (outcome is None or not record["teardown"]):
                    outcome, detail = "fail", "no call or teardown receipt: the test did not finish"
                line = case | {"outcome": outcome, "detail": detail}
                report.write(json.dumps(line | {"ms": round(record["seconds"] * 1000)}, sort_keys=True) + "\n")
        if unrun := [nodeid for nodeid in self.collected if nodeid not in self.records]:
            stopped = " (pytest stopped early)" if session.shouldstop or session.shouldfail else ""
            message = f"{len(unrun)} collected test(s) have no record{stopped}, from {unrun[0]}"
            session.config.get_terminal_writer().line(f"beam-records: {message}", red=True)
            if session.exitstatus == pytest.ExitCode.OK:
                session.exitstatus = pytest.ExitCode.TESTS_FAILED
