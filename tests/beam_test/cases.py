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
* **Platform**: `@pytest.mark.on("posix")`. Other platforms neither run nor report the test.
* **Known bug**: `@pytest.mark.known_bug("R25")`. The test must fail; passing fails the run.

Each test produces one record, written as a JSON line to `--beam-report`.
"""

from __future__ import annotations

import json
import os
import sys

import pytest

from .prerequisites import NEEDS, HostSkip, unavailable

LEVELS = ("pure", "inprocess", "process", "installed", "multitoolchain")
PLATFORMS = ("posix", "linux", "macos", "windows")
# Fixtures that raise a test above `inprocess`; `installation` and `toolchains` live in `installation`.
_LEVEL_FIXTURES = {
    "spawn": "process",
    "products": "process",
    "installation": "installed",
    "toolchains": "multitoolchain",
}


def _fixture_name(need):
    return need.replace("-", "_")


_NEED_FIXTURES = {_fixture_name(need): need for need in NEEDS if need != "lean-worker"}
_FACTS = pytest.StashKey[dict]()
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
    platforms = [platform for marker in item.iter_markers("on") for platform in marker.args]
    if unknown := sorted(set(platforms) - set(PLATFORMS)):
        raise pytest.UsageError(f"{item.nodeid}: unknown platform(s) {unknown}; expected {list(PLATFORMS)}")
    bugs = [marker.args for marker in item.iter_markers("known_bug")]
    if any(len(args) != 1 or not isinstance(args[0], str) or not args[0] for args in bugs) or len(bugs) > 1:
        raise pytest.UsageError(f"{item.nodeid}: `known_bug` names exactly one Track 2 ID")
    return {"level": level, "needs": needs, "platforms": platforms, "bug": bugs[0][0] if bugs else None}


def _list_option(value):
    return None if value in (None, "all") else [part for part in value.split(",") if part]


def pytest_addoption(parser):
    group = parser.getgroup("beam", "Beam case selection and records")
    group.addoption("--beam-levels", metavar="L,...", help="run only these levels (default: all)")
    group.addoption("--beam-needs", metavar="N,...", help="run only tests whose needs are among these (default: all)")
    group.addoption("--beam-unavailable", metavar="N,...", help="needs the runner found unavailable")
    group.addoption("--beam-report", metavar="FILE", help="write one JSON record per test")
    group.addoption("--beam-list", metavar="FILE", help="with --collect-only, write each selected test's facts")


def pytest_configure(config):
    config.addinivalue_line("markers", "on(*platforms): run only on these platforms (posix, linux, macos, windows)")
    config.addinivalue_line("markers", "known_bug(id): a Track 2 bug this test reproduces; passing fails the run")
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
        given = _list_option(config.getoption("--beam-unavailable")) or []
        config.stash[_UNAVAILABLE] = dict.fromkeys(given, "unavailable on this host (beam-test)")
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
    if _FACTS in item.stash:
        # Carried with the report, so a pytest-xdist controller can record a test it never collected.
        report.beam_case = _describe(item)
    bug = item.stash[_FACTS]["bug"] if _FACTS in item.stash else None
    if call.excinfo is not None and call.excinfo.errisinstance(HostSkip):
        report.outcome = "skipped"
        report.longrepr = (str(item.path), item.location[1] or 0, f"host-skip {call.excinfo.value}")
        report.beam_outcome = ("host-skip", str(call.excinfo.value))
    elif bug and report.when == "call":
        if report.failed:
            report.beam_outcome = ("known-bug", f"{bug}: {call.excinfo.exconly() if call.excinfo else ''}")
            report.outcome = "skipped"
            report.longrepr = (str(item.path), item.location[1] or 0, f"known-bug {bug}")
        elif report.passed:
            report.outcome = "failed"
            report.longrepr = f"{bug} no longer reproduces; remove the `known_bug` marker"
    elif report.skipped:
        # Lint bans every other skip; one that happens anyway, in any phase, is not a pass.
        report.outcome = "failed"
        report.longrepr = f"skipped without a declared need: {report.longrepr}"
    return report


def _summary(report):
    text = report.longreprtext.strip().splitlines()
    return (f"{report.when}: " + (text[-1] if text else "failed"))[:2000]


def _describe(item):
    found = item.stash[_FACTS]
    line = {"engine": "pytest", "id": item.nodeid, "level": found["level"], "needs": found["needs"]}
    if found["bug"]:
        line["bug"] = found["bug"]
    return line


def pytest_collection_finish(session):
    if path := session.config.getoption("--beam-list"):
        with open(path, "a", encoding="utf-8") as listing:
            for item in session.items:
                listing.write(json.dumps(_describe(item), sort_keys=True) + "\n")


class _Recorder:
    """One record per test of this session, by node ID; written to `--beam-report` at the end.

    Under pytest-xdist only the controller writes: it sees every worker's reports, including the one
    xdist makes for a test whose worker crashed. That report carries no facts, so its record says so.
    """

    def __init__(self):
        self.records: dict[str, dict] = {}

    def pytest_runtest_logreport(self, report):
        record = self.records.setdefault(report.nodeid, {"case": None, "outcome": "pass", "detail": "", "seconds": 0.0})
        record["case"] = getattr(report, "beam_case", None) or record["case"]
        record["seconds"] += report.duration
        if outcome := getattr(report, "beam_outcome", None):
            if record["outcome"] in ("pass", "known-bug"):
                record["outcome"], record["detail"] = outcome
        elif report.failed and record["outcome"] != "fail":
            record["outcome"], record["detail"] = "fail", _summary(report)

    def pytest_sessionfinish(self, session):
        path = session.config.getoption("--beam-report")
        if not path or hasattr(session.config, "workerinput"):
            return
        with open(path, "a", encoding="utf-8") as report:
            for nodeid, record in self.records.items():
                case = record["case"] or {"engine": "pytest", "id": nodeid, "level": "unknown", "needs": []}
                line = case | {"outcome": record["outcome"], "detail": record["detail"]}
                report.write(json.dumps(line | {"ms": round(record["seconds"] * 1000)}, sort_keys=True) + "\n")
