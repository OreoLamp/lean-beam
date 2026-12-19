# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""`beam-test`: select a suite, build what it needs, run both engines, and summarize their records.

A suite is a selection over levels and needs; nothing here lists cases. `unit`, `fast` and `slow`
form a ladder: each runs everything the one before it does, and more. A run has fixed phases:

    lint      the suite's lint checks, alongside phase 1
    phase 1   SDK admission -> `lake build` for the selected levels and needs -> both engines'
              listings -> checks of the needs the selected cases declare
    phase 2   beam-test-engine and pytest (sharing `--jobs` processes), and the suite's other steps,
              concurrently
    summary   from both engines' records, plus each other step's exit status

Steps that are not cases of either engine live in `FROZEN`: each subject awaits a Track 3
decision, and entries are only removed, by the change that decides the named ID.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

import psutil
from _pytest.mark.expression import Expression

from . import REPO_ROOT, processes
from .cases import platform_matches
from .env import FORBID_HOST_SKIPS, SCRATCH_ROOT, build_environment, case_environment, host, require_unoptimized_python
from .guards import Cleanliness
from .installation import discard_shared_builds
from .lint import CHECKS
from .prerequisites import NEEDS, require_known, unavailable
from .scratch import exclusive, remove_scratch, scratch_root
from .sdk import REPO_TOOLCHAIN_MARKER, admit, exe, lake, lean

# Every step is bounded, so a hang ends as a labelled failure with its output tail.
STEP_TIMEOUT = 900
BUILD_TIMEOUT = 3600
PYTEST_LEVELS = ("inprocess", "process", "installed", "multitoolchain")
# Named explicitly: pytest registers `tests/py/conftest.py`'s options only for a named path.
PYTEST_ROOT = "tests/py"


@dataclass(frozen=True)
class Selection:
    """The levels a suite runs, and whether tests with needs are included."""

    levels: tuple[str, ...]
    with_needs: bool


# The local ladder, cheapest first: each rung runs the levels, steps and lint checks of the rungs
# before it, plus its own.
LADDER = ("unit", "fast", "slow")
SELECTIONS = {
    "unit": Selection(("pure", "inprocess"), with_needs=False),
    "fast": Selection(("pure", "inprocess", "process", "installed"), with_needs=True),
    "slow": Selection(("pure", "inprocess", "process", "installed", "multitoolchain"), with_needs=True),
}
# The lint checks each rung adds to the ones before it; `lint` itself runs them all.
LINT = {"unit": ("daemon-safety", "task-priority", "lean-tests"), "fast": ("markdown",)}


def rungs(suite):
    """`suite` and the ladder rungs it includes; a suite off the ladder is only itself."""
    return LADDER[: LADDER.index(suite) + 1] if suite in LADDER else (suite,)


# What a selection builds: the engine and the peer cases start as a stand-in at any level, always;
# real Lean workers and anything above `inprocess` need the products, fixtures and plugins that
# `beamTestProducts` groups.
ENGINE_TARGET = "beam-test-engine"
PEER_TARGET = "beam-test-peer"
PRODUCTS_TARGET = "beamTestProducts"
# The semantic models' laws and schedules are checked by building them; no case imports every model.
MODEL_TARGET = "BeamModel"
_ENGINE = REPO_ROOT / ".lake/build/bin" / exe(ENGINE_TARGET)
# Project modules that documents a Lean worker opens import; the worker loads their built `.olean`.
WORKER_DOCUMENT_TARGETS = (
    "BeamTest.Fixtures.Deps.DepA",
    "BeamTest.LSP.Requests.RunAt.CommandLinterSupport",
    "BeamTest.LSP.Requests.RunAt.SuggestionSupport",
)


@dataclass(frozen=True)
class Step:
    suite: str
    name: str
    command: tuple
    # The Track 3 decision that retires the step.
    retired_by: str
    construction: bool = False
    timeout: float = STEP_TIMEOUT
    # Lake targets the step needs, built with its suite's phase 1.
    targets: tuple = ()
    # Run with the admitted SDK first on `PATH` and the checkout's built modules as `LEAN_PATH`.
    sdk_env: bool = False
    # The platforms the step runs on, as a case's `on` (empty: all); elsewhere it is neither run nor reported.
    on: tuple = ()


_PYTHON = sys.executable
_FENCED = (_PYTHON, "-m", "pytest", "-c", "tests/fenced/pytest.ini", "--rootdir", ".", "-q")
# Its checked-in corpus names Linux artifacts.
_FENCED_LINUX = "tests/fenced/test_installation_manifest.py"
FROZEN = [
    # Bash, and the pytest modules that test Bash, run on POSIX only.
    Step("fast", "fenced.pytest", (*_FENCED, f"--ignore={_FENCED_LINUX}", "tests/fenced"), "T3-1", on=("posix",)),
    Step("fast", "fenced.manifest", (*_FENCED, _FENCED_LINUX), "T3-1", on=("linux",)),
    Step(
        "slow",
        "install.publication",
        ("bash", "tests/test-install-publication.sh"),
        "T3-1",
        construction=True,
        on=("posix",),
    ),
    Step("slow", "install.lock", ("bash", "tests/test-install-lock.sh"), "T3-1", construction=True, on=("posix",)),
    Step(
        "install",
        "install",
        ("bash", "tests/test-beam-install.sh"),
        "T3-1",
        construction=True,
        timeout=3600,
        on=("posix",),
    ),
    # The handle API and every test that mints handles: `T3-3` decides them (D5 F1).
    *(
        Step("fast", f"lsp.{name}", (f".lake/build/bin/{exe(target)}",), "T3-3", targets=(target,), sdk_env=True)
        for name, target in (
            ("handle-api", "beam-lsp-handle-api-test"),
            ("handle-restart", "beam-lsp-handle-restart-test"),
            ("handle-lifecycle", "beam-lsp-handle-lifecycle-test"),
            ("nested-handle-failure", "beam-lsp-nested-handle-failure-test"),
        )
    ),
    *(
        Step(
            "fast",
            f"lsp.scenario.{scenario.stem}",
            (f".lake/build/bin/{exe('beam-lsp-scenario-test')}", scenario.relative_to(REPO_ROOT).as_posix()),
            "T3-3",
            targets=("beam-lsp-scenario-test",),
            sdk_env=True,
        )
        for scenario in sorted((REPO_ROOT / "tests/scenario").glob("handle*.scn"))
    ),
    Step(
        "fast",
        "lsp.mcts-proof-search",
        ("lean", "--run", "tests/lean/BeamTest/LSP/Scenario/MctsProofSearchTest.lean"),
        "T3-3",
        targets=("BeamTest.LSP.Handle.Support", "BeamTest.LSP.Scenario.MctsProofFixture"),
        sdk_env=True,
    ),
]
SUITES = (*LADDER, "install", "lint", "list")


def parse_args(argv):
    parser = argparse.ArgumentParser(
        prog="beam-test", description=__doc__, allow_abbrev=False, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument(
        "suites", nargs="+", choices=SUITES, metavar="SUITE", help=f"one or more of {', '.join(SUITES)}"
    )
    parser.add_argument(
        "-k", metavar="EXPRESSION", help="pytest -k expression; Lean case IDs and step names are matched the same way"
    )
    parser.add_argument("--forbid-host-skips", action="store_true", help="fail the run for any host skip (CI)")
    parser.add_argument("-x", action="store_true", help="stop pytest at the first failure")
    parser.add_argument("-v", action="count", default=0)
    parser.add_argument("--durations", type=int, default=5, help="pytest's slowest-test report (default 5)")
    parser.add_argument(
        "--jobs",
        type=int,
        metavar="N",
        help="processes for the Lean cases and pytest, split between them, at least one each "
        "(default: one per CPU, at most one per GiB of available memory)",
    )
    args = parser.parse_args(argv)
    if len(set(args.suites)) != len(args.suites):
        parser.error("name each suite once")
    if "list" in args.suites and len(args.suites) > 1:
        parser.error("`list` runs alone")
    if len(set(args.suites) & set(LADDER)) > 1:
        parser.error(f"name one of {', '.join(LADDER)}: each runs the ones before it")
    if args.durations < 0:
        parser.error("--durations must be nonnegative")
    if args.jobs is not None and args.jobs < 1:
        parser.error("--jobs must be positive")
    if args.k:
        try:
            Expression.compile(args.k)
        except SyntaxError as error:
            parser.error(f"-k: {error}")
    return args


def default_jobs():
    """`--jobs` when not given: one process per CPU, each with a GiB of available memory, since
    measured runs need about 0.3 GB per process besides what they share."""
    return max(1, min(os.process_cpu_count() or 1, psutil.virtual_memory().available // (1 << 30)))


def shares(jobs, cases):
    """`jobs` split into Lean engine processes for `cases` selected Lean cases and pytest workers.

    Half each, because measured `fast` runs were slowest when either side got less than half; the
    engines never get more processes than cases, and pytest always gets at least one.
    """
    engines = min((jobs + 1) // 2, cases)
    return engines, max(1, jobs - engines)


def selects(expression, name):
    """pytest's `-k` over one name: each identifier matches a case-insensitive substring of it."""
    return Expression.compile(expression).evaluate(lambda ident: ident.lower() in name.lower())


class Run:
    """One `beam-test` invocation: its scratch, outcomes and records."""

    def __init__(self, scratch, args):
        self.scratch = scratch
        self.args = args
        self.failures: list[str] = []
        self.steps: list[tuple[str, str, float]] = []
        # Suite steps that ran, so `-k` can tell a filter that selected nothing at all.
        self.selected_steps: list[str] = []
        self.records: list[dict] = []
        # Set on interrupt: lanes still winding down start no further commands.
        self.interrupted = False

    def command(self, name, argv, *, construction=False, timeout=STEP_TIMEOUT, owned=None, quiet=False, accepted=(0,)):
        """Run one bounded command from the checkout; print its output unless it passed quietly."""
        if self.interrupted:
            return False
        root = self.scratch / "env" / name
        # Retiring callers refuse their own host skips through `legacy.host_skip`.
        forbid = {FORBID_HOST_SKIPS: "1"} if self.args.forbid_host_skips else {}
        env = (build_environment if construction else case_environment)(root, {**forbid, **(owned or {})})
        start = time.monotonic()
        try:
            result = processes.run(argv, cwd=REPO_ROOT, env=env, timeout=timeout, scratch=env["TMPDIR"])
        except subprocess.TimeoutExpired as error:
            _show(name, error.output, error.stderr)
            return self._finish(name, start, f"exceeded {timeout:g}s")
        except processes.UnsettledGroup as error:
            _show(name, error.result.stdout, error.result.stderr)
            return self._finish(name, start, str(error))
        if result.returncode not in accepted or not quiet:
            _show(name, result.stdout, result.stderr)
        return self._finish(name, start, "" if result.returncode in accepted else f"exited {result.returncode}")

    def _finish(self, name, start, failure):
        elapsed = time.monotonic() - start
        self.steps.append((name, failure, elapsed))
        outcome = f"failed {name} in {elapsed:.1f}s ({failure})" if failure else f"passed {name} in {elapsed:.1f}s"
        print(f"[beam-test] {outcome}", flush=True)
        if failure:
            self.failures.append(f"{name}: {failure}")
        return not failure

    def records_from(self, path):
        """Add the records `path` holds, if it exists; return them."""
        lines = path.read_text(encoding="utf-8").splitlines() if path.exists() else []
        records = [json.loads(line) for line in lines if line]
        self.records += records
        return records


def _show(name, stdout, stderr):
    for stream, text in ((sys.stdout, stdout), (sys.stderr, stderr)):
        if text:
            print(f"--- {name} ---\n{text.rstrip()}", file=stream, flush=True)


@contextlib.contextmanager
def _lanes(run):
    """A thread pool whose commands are killed, not awaited, when the run is interrupted."""
    with ThreadPoolExecutor() as pool:
        try:
            yield pool
        except KeyboardInterrupt:
            run.interrupted = True
            processes.kill_active()
            raise


def _lint(run, names):
    def check(name):
        start = time.monotonic()
        result = CHECKS[name](repo=REPO_ROOT, check_only=True)
        if not result.ok:
            _show(f"lint.{name}", result.output, "")
        return run._finish(f"lint.{name}", start, "" if result.ok else "failed")

    with _lanes(run) as pool:
        return all(pool.map(check, names))


def _build(run, targets, sdk):
    """Phase 1's `lake build`, exclusive across runs on this checkout: Lake locks only its
    configuration, so concurrent builds of one `.lake` would race on its outputs. A run that has to
    wait says so, since another run's build can take minutes."""
    lock = REPO_ROOT / ".lake/beam-test.lock"
    lock.parent.mkdir(exist_ok=True)

    def waiting():
        print(f"[beam-test] waiting for another beam-test run's build on this checkout ({lock})", flush=True)

    with exclusive(lock, waiting):
        return run.command(
            "build", [lake(sdk), "build", *targets], construction=True, timeout=BUILD_TIMEOUT, quiet=True
        )


def _needs(run, cases):
    """The unavailable needs among those `cases` declare, each with why, or None when a required one
    is missing (a run failure)."""
    missing = unavailable({need for case in cases for need in case["needs"]}, run.scratch)
    print(f"[beam-test] unavailable needs of the selected cases: {', '.join(missing) or 'none'}", flush=True)
    required = [f"need {need}: {reason}" for need, reason in missing.items() if NEEDS[need].required]
    run.failures += required
    return None if required else missing


def _lean_selection(run, suite):
    """The engine's selection arguments for `suite` and the facts of the Lean cases it selects."""
    selection = SELECTIONS[suite]
    levels = [level for level in selection.levels if level in ("pure", "inprocess", "process")]
    if not levels:
        return [], []
    chosen = ["--level", ",".join(levels)]
    if not selection.with_needs:
        chosen += ["--needs", ""]
    return chosen, [case for case in _listed(run, chosen) if not run.args.k or selects(run.args.k, case["id"])]


def _lean(run, suite, chosen, ids, engines, missing, sdk):
    # Processes, not threads in one engine: docs/TESTING.md says why (Lean's thread stacks and `fork`).
    shards = [ids[index::engines] for index in range(engines)]
    with _lanes(run) as pool:
        lanes = [
            pool.submit(_lean_shard, run, suite, index, cases, chosen, missing, sdk)
            for index, cases in enumerate(shards)
        ]
        for lane in lanes:
            lane.result()


def _lean_shard(run, suite, index, ids, chosen, missing, sdk):
    """One engine process over `ids` (it runs them in ID order), with its own scratch and report."""
    name = f"lean.{index}"
    # One report per suite and shard: a run may select several suites, and each report is read once.
    report = run.scratch / f"{suite}.{name}.jsonl"
    cases = run.scratch / f"{suite}.{name}.cases"
    cases.write_text("".join(f"{case}\n" for case in ids), encoding="utf-8")
    # The run's scratch is removed with the run, including what a killed case leaves behind.
    scratch = run.scratch / f"{suite}.{name}"
    scratch.mkdir()
    # Cases start `lean` and `lake` from the SDK this run admitted and built with.
    argv = [_ENGINE, *chosen, "--cases", cases, "--report", report, "--scratch", scratch, "--sdk", sdk]
    if missing:
        argv += ["--unavailable", json.dumps(missing)]
    run.command(name, argv, owned={"LEAN_ABORT_ON_PANIC": "1"}, quiet=True)
    records = _lean_records(report)
    run.records += records
    _require_one_record_each(run, name, ids, records)


def _require_one_record_each(run, name, ids, records, stopped=False):
    """The selected IDs are authoritative, whatever the engine's exit: each has exactly one record,
    unless `stopped` (pytest's `-x`) explains the missing ones."""
    seen = [record["id"] for record in records]
    if unrun := [case for case in ids if case not in seen]:
        reason = "did not run after -x stopped pytest" if stopped else "never ran"
        run.failures.append(f"{name}: {len(unrun)} selected case(s) {reason}, from {unrun[0]}")
    if stray := sorted({case for case in seen if case not in ids or seen.count(case) > 1}):
        run.failures.append(f"{name}: unselected or repeated record(s) for {', '.join(stray)}")


def _lean_records(report):
    """The engine's terminal records. A case it started but did not finish (the engine stopped at
    a deadline, a crash or a panic) fails, so the summary names it."""
    final, started = [], {}
    if report.exists():
        for line in report.read_text(encoding="utf-8").splitlines():
            if line:
                record = json.loads(line)
                if record["outcome"] == "started":
                    started[record["id"]] = record
                else:
                    final.append(record)
    finished = {record["id"] for record in final}
    unfinished = [
        record
        | {"outcome": "fail", "detail": "unfinished: the engine stopped while running this case (see the lean output)"}
        for case, record in started.items()
        if case not in finished
    ]
    return [*final, *unfinished]


def _listed(run, chosen):
    """The facts of the cases the engine selects for `chosen`, in the order it runs them."""
    listing = processes.run(
        [_ENGINE, "--list", "--json", *chosen],
        cwd=REPO_ROOT,
        env=case_environment(run.scratch / "env/lean-list"),
        timeout=60,
    )
    if listing.returncode:
        raise SystemExit(f"beam-test-engine --list failed: {listing.stderr.strip()}")
    return [json.loads(line) for line in listing.stdout.splitlines() if line]


def _pytest_command(basetemp, *options):
    """pytest on `tests/py` with this checkout's configuration and `basetemp` as its scratch, which
    pytest clears first: each session gets its own."""
    basetemp.parent.mkdir(parents=True, exist_ok=True)
    config = ["-c", REPO_ROOT / "pyproject.toml", "--rootdir", REPO_ROOT, "-p", "no:cacheprovider"]
    return [_PYTHON, "-m", "pytest", *config, "--basetemp", basetemp, *options, REPO_ROOT / PYTEST_ROOT]


def _pytest_selection(run, suite):
    """pytest's selection options for `suite`."""
    selection = SELECTIONS[suite]
    levels = [level for level in selection.levels if level in PYTEST_LEVELS]
    options = ["--beam-levels", ",".join(levels), "--beam-needs", "all" if selection.with_needs else ""]
    return [*options, "-k", run.args.k] if run.args.k else options


def _pytest_listed(run, name, options):
    """The facts of the tests pytest collects with `options`, or None if collection failed."""
    listing = run.scratch / f"{name}.jsonl"
    argv = _pytest_command(run.scratch / name, "--collect-only", "-q", "--beam-list", listing, *options)
    # Exit 5: nothing collected, which is the selection's answer.
    if not run.command(name, argv, owned={"PYTEST_DISABLE_PLUGIN_AUTOLOAD": "1"}, quiet=True, accepted=(0, 5)):
        return None
    return [json.loads(line) for line in listing.read_text(encoding="utf-8").splitlines() if line]


def _pytest(run, suite, missing, workers, ids):
    """One pytest session over `suite`. With `ids`, the tests its inventory listed, each must have
    exactly one record: the session collects again, and may select differently."""
    report = run.scratch / f"{suite}.pytest.jsonl"
    argv = _pytest_command(
        run.scratch / "pytest" / suite,
        *_pytest_selection(run, suite),
        "--beam-report",
        report,
        "--beam-unavailable",
        json.dumps(missing),
        "--durations",
        str(run.args.durations),
        *(["-q"] if not run.args.v else ["-v"] * run.args.v),
    )
    if run.args.x:
        argv.append("-x")
    if workers > 1:
        # Named, because plugin autoload is off.
        argv += ["-p", "xdist", "-n", str(workers), "--dist", "load"]
    # Under `-k`, pytest selecting none of its cases is the filter's answer, not a failure (exit 5);
    # `summarize` fails a run whose filter selects nothing at all.
    accepted = (0, 5) if run.args.k else (0,)
    # The run's scratch root, which a case environment does not inherit: the `toolchains` fixture keeps
    # its incremental build there, beside the runs.
    owned = {"PYTEST_DISABLE_PLUGIN_AUTOLOAD": "1", SCRATCH_ROOT: str(run.scratch.parent)}
    if run.command("pytest", argv, owned=owned, accepted=accepted) and not report.exists():
        # The records plugin writes the report, even an empty one, whenever its session ends.
        run.failures.append("pytest: passed without writing its records")
    records = run.records_from(report)
    if ids is not None:
        stopped = run.args.x and any(record["outcome"] == "fail" for record in records)
        _require_one_record_each(run, "pytest", ids, records, stopped)


def _suite_steps(run, suite):
    """The suite's steps for this platform; `-k` selects them by name, as it selects Lean cases by ID."""
    return [
        step
        for step in FROZEN
        if step.suite in rungs(suite)
        and (not step.on or any(platform_matches(platform) for platform in step.on))
        and (not run.args.k or selects(run.args.k, step.name))
    ]


def _sdk_env(sdk):
    """What an `sdk_env` step needs from the build, stated once instead of loading the Lake
    workspace per step: the admitted SDK's tools and the checkout's built modules."""
    return {
        "PATH": str(lean(sdk).parent) + os.pathsep + host()["PATH"],
        "LEAN_PATH": str(REPO_ROOT / ".lake/build/lib/lean"),
    }


def _steps(run, suite, sdk):
    for step in _suite_steps(run, suite):
        run.selected_steps.append(step.name)
        owned = _sdk_env(sdk) if step.sdk_env else None
        run.command(step.name, list(step.command), construction=step.construction, timeout=step.timeout, owned=owned)


def _engines(run, suite, sdk):
    """Lint alongside phase 1, then the engines and the suite's other steps concurrently."""
    selection = SELECTIONS[suite]
    targets = [ENGINE_TARGET, PEER_TARGET, MODEL_TARGET]
    if selection.with_needs:
        targets += [PRODUCTS_TARGET, *WORKER_DOCUMENT_TARGETS]
    targets += [target for step in _suite_steps(run, suite) for target in step.targets]
    with _lanes(run) as pool:
        linted = pool.submit(_lint, run, [name for rung in rungs(suite) for name in LINT.get(rung, ())])
        # Phase 2 is judged by this suite's own phase 1, not by failures elsewhere in the run.
        if _build(run, targets, sdk) and (selected := _selected(run, suite)) is not None:
            chosen, cases, missing, tests = selected
            ids = [case["id"] for case in cases]
            jobs = run.args.jobs or default_jobs()
            engines, workers = shares(jobs, len(ids))
            print(
                f"[beam-test] {suite}: --jobs {jobs}: {engines} Lean engine(s), {workers} pytest worker(s)", flush=True
            )
            lanes = [
                pool.submit(_lean, run, suite, chosen, ids, engines, missing, sdk),
                pool.submit(_pytest, run, suite, missing, workers, tests),
                pool.submit(_steps, run, suite, sdk),
            ]
            for lane in lanes:
                lane.result()
        linted.result()


def _selected(run, suite):
    """The Lean selection of `suite` (engine arguments and cases), the unavailable needs among
    those its cases in both engines declare, and the IDs of its pytest tests where they were
    listed (suites with needs; None otherwise); None when the suite cannot run (a listing failed
    or a required need is missing)."""
    chosen, cases = _lean_selection(run, suite)
    if not SELECTIONS[suite].with_needs:
        return chosen, cases, {}, None
    collected = _pytest_listed(run, f"{suite}.pytest.collect", _pytest_selection(run, suite))
    missing = None if collected is None else _needs(run, [*cases, *collected])
    return None if missing is None else (chosen, cases, missing, [test["id"] for test in collected])


def list_cases(run, sdk):
    """Every case of both engines (engine, id, level and needs), or None after a failure."""
    if not _build(run, [ENGINE_TARGET], sdk):
        return None
    records = _listed(run, [])
    if (collected := _pytest_listed(run, "pytest.collect", [])) is None:
        return None
    records += collected
    try:
        require_known({need for record in records for need in record["needs"]}, "case listing")
    except ValueError as error:
        run.failures.append(str(error))
        return None
    return records


def _size(root):
    """Bytes in the files under `root`, not following links; unreadable entries count as empty."""
    total = 0
    for directory, _, files in os.walk(root):
        for name in files:
            with contextlib.suppress(OSError):
                total += os.lstat(os.path.join(directory, name)).st_size
    return total


def summarize(run):
    """Print the summary; return the exit status."""
    by_outcome: dict[str, list[dict]] = {}
    for record in run.records:
        by_outcome.setdefault(record["outcome"], []).append(record)
    for record in by_outcome.get("fail", []):
        print(f"  FAIL {record['engine']} {record['id']} [{record['level']}]: {record['detail']}")
    skips = by_outcome.get("host-skip", [])
    for record in skips:
        print(f"  host-skip {record['engine']} {record['id']}: {record['detail']}")
    for record in by_outcome.get("known-bug", []):
        # The detail starts with the bug's ID, then the failure that matched its marker.
        detail = " ".join(record["detail"].split())
        print(f"  known-bug {record['engine']} {record['id']}: {detail[:300]}")
    counts: dict[tuple[str, str], int] = {}
    for record in run.records:
        counts[record["engine"], record["level"]] = counts.get((record["engine"], record["level"]), 0) + 1
    print(
        "[beam-test] cases: "
        + (", ".join(f"{engine} {level} {count}" for (engine, level), count in sorted(counts.items())) or "none")
    )
    print(
        "[beam-test] outcomes: "
        + ", ".join(f"{len(by_outcome.get(name, []))} {name}" for name in ("pass", "fail", "host-skip", "known-bug"))
    )
    failed = list(run.failures)
    # Only a run that got as far as its selections can say its filter selected nothing.
    if run.args.k and not run.records and not run.selected_steps and not failed:
        failed.append(f"-k {run.args.k!r} selected no case or step")
    if skips and run.args.forbid_host_skips:
        failed.append(f"{len(skips)} host skip(s) under --forbid-host-skips")
    for failure in failed:
        print(f"  failed {failure}")
    return int(bool(failed or by_outcome.get("fail")))


def _execute(run, suites):
    """Run `suites`; for `list`, return the listing. `lint` alone needs no SDK."""
    sdk = None
    if suites != ["lint"]:
        selector, sdk = admit(REPO_ROOT, REPO_TOOLCHAIN_MARKER)
        print(f"[beam-test] SDK {selector}: {sdk}", flush=True)
    if suites == ["list"]:
        return list_cases(run, sdk)
    for suite in suites:
        if suite in SELECTIONS:
            _engines(run, suite, sdk)
        elif suite == "lint":
            _lint(run, tuple(CHECKS))
        else:
            _steps(run, suite, sdk)
    return None


def main(argv=None):
    require_unoptimized_python()
    args = parse_args(argv)
    try:
        root = scratch_root()
    except ValueError as error:
        print(f"beam-test: {SCRATCH_ROOT}: {error}", file=sys.stderr)
        return 2
    listing = args.suites == ["list"]
    scratch = Path(tempfile.mkdtemp(prefix="beam-test-", dir=root)).resolve()
    run = Run(scratch, args)
    cleanliness = Cleanliness()
    listed = None
    try:
        # A listing's stdout is its JSON lines only; its progress goes to stderr.
        with contextlib.redirect_stdout(sys.stderr) if listing else contextlib.nullcontext():
            listed = _execute(run, args.suites)
    except SystemExit as error:
        run.failures.append(str(error))
    except KeyboardInterrupt:
        run.interrupted = True
        run.failures.append("interrupted; later steps did not run")
    except BaseException:
        print(f"[beam-test] kept scratch after a harness error: {scratch}", file=sys.stderr)
        raise
    if changes := cleanliness.changes():
        run.failures.append(
            "cleanliness: places tests must not write changed during the run. If you edited the checkout or "
            "installed something meanwhile, rerun; otherwise a test wrote there:\n    " + "\n    ".join(changes)
        )
    if listing:
        for failure in run.failures:
            print(f"  failed {failure}", file=sys.stderr)
        status = int(bool(run.failures) or listed is None)
    else:
        status = summarize(run)
    # Decided after the summary, which can fail a run whose commands all passed.
    if status:
        # A rerun rebuilds the shared installations; the evidence is each test's own scratch.
        for basetemp in (scratch / "pytest").glob("*"):
            discard_shared_builds(basetemp)
        print(
            f"[beam-test] kept scratch with failure evidence ({_size(scratch) >> 20} MiB): {scratch}", file=sys.stderr
        )
    else:
        try:
            remove_scratch(scratch)
        except OSError as error:
            print(f"[beam-test] failed: the run's scratch could not be removed: {error}", file=sys.stderr)
            status = 1
    if listing and not status:
        _print_listing(listed)
    return 130 if run.interrupted else status


def _print_listing(records):
    try:
        for record in records:
            print(json.dumps(record, sort_keys=True))
        sys.stdout.flush()
    except BrokenPipeError:
        # The reader, such as `head`, has enough. Python flushes stdout again at exit, so give it an open one.
        with open(os.devnull, "w", encoding="utf-8") as devnull:
            os.dup2(devnull.fileno(), sys.stdout.fileno())
