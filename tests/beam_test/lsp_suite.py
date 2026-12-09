# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The keep-going LSP suite, split into independently reportable cases, and its report checks."""

from __future__ import annotations

import difflib
import sys
from subprocess import CompletedProcess
from typing import Any

from .installation_fixture import EXE
from .json_wire import decode_json, same_json_scalar
from .runner import Step

INTERACTIVE_RUNNER = "beam-lsp-test"
SCENARIO_RUNNER = "beam-lsp-scenario-test"

INTERACTIVE_CASES = (
    "asyncEditAwait",
    "commandBasis",
    "commandBlankLine",
    "commandEOF",
    "commandLoggedError",
    "commandNoLeak",
    "commandOutput",
    "proofBasis",
    "proofBasisBefore",
    "proofBulletBlank",
    "proofBulletComment",
    "proofClosedTermBoundary",
    "proofConstructorBoundary",
    "proofInductionWith",
    "proofLoggedError",
    "proofNestedBulletWhitespace",
    "proofNestedConstructorOrder",
    "proofNestedRightSibling",
    "proofNestedHave",
    "proofTermAscriptionError",
)

SCENARIO_CASES = (
    "cancelPending",
    "cancelInnerPolling",
    "changePending",
    "editOtherDocWhilePending",
    "handleCancelDsl",
    "handleDsl",
    "handleNestedBranchDsl",
    "handleNestedRightBranchDsl",
    "handleProofBranchDsl",
    "handleSearchCancelDsl",
    "inDocumentPositions",
    "outOfRangeLine",
    "outOfRangeCharacter",
    "phase2HighConcurrency",
    "twoDocsSync",
    "closePending",
)

BUILD_TARGETS = (
    "Beam.LSP:shared",
    "BeamTest",
    "BeamTest.Fixtures.Deps.DepA",
    # `BeamTest` builds only its root's imports. Interpreted cases need their other imports built too.
    "BeamTest.LSP.Handle.Support",
    "BeamTest.LSP.Scenario.MctsProofFixture",
    INTERACTIVE_RUNNER,
    SCENARIO_RUNNER,
    "beam-lsp-handle-api-test",
    "beam-lsp-handle-restart-test",
    "beam-lsp-handle-lifecycle-test",
    "beam-lsp-nested-handle-failure-test",
    "beam-lsp-request-surface-test",
)

PROGRAMMATIC_CASES = (
    ("scenario-api", "tests/lean/BeamTest/LSP/Scenario/ApiTest.lean", None, ()),
    ("import-basis-state", "tests/lean/BeamTest/LSP/ImportBasisStateTest.lean", None, ()),
    ("scenario-stress", "tests/lean/BeamTest/LSP/Scenario/StressTest.lean", None, ()),
    ("handle-api", None, "beam-lsp-handle-api-test", ()),
    ("handle-restart", None, "beam-lsp-handle-restart-test", ()),
    ("handle-lifecycle", None, "beam-lsp-handle-lifecycle-test", ()),
    ("mcts-proof-search", "tests/lean/BeamTest/LSP/Scenario/MctsProofSearchTest.lean", None, ()),
    ("parallel-grind-batch", "tests/lean/BeamTest/LSP/Scenario/ParallelGrindBatchTest.lean", None, ()),
    ("request-surface", None, "beam-lsp-request-surface-test", ()),
    ("search-workload", "tests/lean/BeamTest/LSP/Scenario/SearchWorkloadReport.lean", None, ("48", "20260321")),
    ("nested-handle-failure", None, "beam-lsp-nested-handle-failure-test", ()),
)


def _run_executable(ctx, executable: str, *arguments: str) -> CompletedProcess[str]:
    binary = ctx.repo / ".lake/build/bin" / f"{executable}{EXE}"
    return ctx.run(ctx.lake, "env", binary, *arguments, phase="execution", quiet=True)


def _programmatic_case(ctx, name: str, source: str | None, executable: str | None, arguments: tuple[str, ...]) -> None:
    if source is not None:
        completed = ctx.run(ctx.lake, "env", "lean", "--run", source, *arguments, phase="execution", quiet=True)
    else:
        assert executable is not None
        completed = _run_executable(ctx, executable, *arguments)

    if name == "search-workload":
        validate_search_workload(completed.stdout)


def _interactive_case(ctx, name: str) -> None:
    source = f"tests/interactive/{name}.lean"
    completed = _run_executable(ctx, INTERACTIVE_RUNNER, source)
    expected_path = ctx.repo / "tests" / "interactive" / "expected" / f"{name}.out"
    expected = expected_path.read_text(encoding="utf-8")
    actual = completed.stderr
    if actual != expected:
        diff = "".join(
            difflib.unified_diff(
                expected.splitlines(keepends=True),
                actual.splitlines(keepends=True),
                fromfile=str(expected_path),
                tofile=f"{name} stderr (captured)",
            )
        )
        raise AssertionError(
            f"interactive golden mismatch for {ctx.repo / source}\n{diff or '(content differs without line diff)'}"
        )


def _scenario_case(ctx, name: str) -> None:
    _run_executable(ctx, SCENARIO_RUNNER, f"tests/scenario/{name}.scn")


def _metadata_check(ctx) -> None:
    ctx.run(sys.executable, str(ctx.repo / "tests/lsp-coverage/check.py"), phase="execution", quiet=True)


def _build(ctx) -> None:
    ctx.build(*BUILD_TARGETS)


def _inventory_check(ctx) -> None:
    """Fail when a fixture file exists without a registered case, or a case lacks its file."""
    for kind, cases, folder, suffix in (
        ("interactive", INTERACTIVE_CASES, "tests/interactive", ".lean"),
        ("scenario", SCENARIO_CASES, "tests/scenario", ".scn"),
    ):
        present = {path.name.removesuffix(suffix) for path in (ctx.repo / folder).glob(f"*{suffix}")}
        registered = set(cases)
        if len(registered) != len(cases) or present != registered:
            raise AssertionError(
                f"{kind} cases differ from {folder}/*{suffix}: "
                f"unregistered {sorted(present - registered)}, missing {sorted(registered - present)}, "
                f"duplicates {sorted(name for name in registered if cases.count(name) > 1)}"
            )


def lsp_steps(ctx) -> list[Step]:
    """Return the prerequisites and cases of the LSP suite."""
    steps = [
        Step("lsp.inventory", lambda: _inventory_check(ctx)),
        Step("lsp.metadata", lambda: _metadata_check(ctx)),
        Step("lsp.build", lambda: _build(ctx), needs=("sdk.repo",)),
    ]

    for name in INTERACTIVE_CASES:
        steps.append(
            Step(f"lsp.interactive.{name}", lambda name=name: _interactive_case(ctx, name), needs=("lsp.build",))
        )

    for name in SCENARIO_CASES:
        steps.append(Step(f"lsp.scenario.{name}", lambda name=name: _scenario_case(ctx, name), needs=("lsp.build",)))

    for name, source, executable, arguments in PROGRAMMATIC_CASES:
        steps.append(
            Step(
                f"lsp.programmatic.{name}",
                lambda name=name, source=source, executable=executable, arguments=arguments: _programmatic_case(
                    ctx, name, source, executable, arguments
                ),
                needs=("lsp.build",),
            )
        )

    return steps


def _require(condition: bool, label: str, actual: Any) -> None:
    if not condition:
        raise ValueError(f"{label}: unexpected value {actual!r}")


def _equal(report: dict[str, Any], key: str, expected: Any, *, label: str | None = None) -> None:
    actual = report.get(key)
    _require(same_json_scalar(actual, expected), label or key, actual)


def _minimum(report: dict[str, Any], key: str, minimum: int, *, label: str | None = None) -> None:
    actual = report.get(key)
    _require(type(actual) is int and actual >= minimum, label or key, actual)


def validate_search_workload(output: str) -> None:
    """Check the JSON on stdout against the suite's fixed 48-playout workload."""
    try:
        report = decode_json(output.encode())
    except ValueError as error:
        # The runner does not echo stdout from a successful quiet command, so show it here.
        raise ValueError(f"search-workload: invalid JSON on stdout: {error}; stdout was {output[:2000]!r}") from error
    if not isinstance(report, dict):
        raise ValueError(f"search-workload: expected a JSON object on stdout, got {type(report).__name__}")

    playouts = 48
    _equal(report, "kind", "searchWorkloadReport")
    _equal(report, "fixture", "tests/scenario/docs/MctsProof.lean")
    _equal(report, "playoutsRequested", playouts)
    _equal(report, "baseSeed", 20260321)
    _minimum(report, "rootGoalCount", 1)
    _minimum(report, "avgStepsPerPlayout", 2)
    _minimum(report, "maxStepsPerPlayout", 3)

    ops = report.get("ops")
    _require(isinstance(ops, dict), "ops", ops)
    # MctsProof has 7 conjunctions and 8 leaves. The root and first branch split two
    # conjunctions, leaving 13 steps on the linear path to solve each playout.
    for name, check_count, expected in (
        ("mint", _equal, 1),
        ("linearSuccess", _equal, 13 * playouts),
        ("branchSuccess", _minimum, playouts),
        ("failureProbe", _minimum, 10),
        ("release", _minimum, playouts + 1),
    ):
        entry = ops.get(name)
        _require(isinstance(entry, dict), f"ops.{name}", entry)
        check_count(entry, "count", expected, label=f"ops.{name}.count")

    histogram = report.get("goalHistogram")
    _require(isinstance(histogram, list), "goalHistogram", histogram)
    for entry in histogram:
        _require(isinstance(entry, dict), "goalHistogram entry", entry)
        _minimum(entry, "goals", 0, label="goalHistogram.goals")
        _minimum(entry, "count", 1, label="goalHistogram.count")
    _require(any(entry["goals"] == 0 for entry in histogram), "goalHistogram zero-goal bucket", histogram)
    _minimum(report, "totalWallTimeUs", 0)
