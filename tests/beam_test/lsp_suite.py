# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The keep-going LSP suite, split into independently reportable cases."""

from __future__ import annotations

import difflib
import json
import sys
from collections.abc import Callable
from pathlib import Path

from .lsp_reports import validate_parallel_grind_batch, validate_search_workload
from .runner import Step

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
    "handleInvalidationDsl",
    "handleLinearDsl",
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


def _lean_run(ctx, source: Path, *arguments: str) -> tuple[str, str]:
    """Run an interpreted Lean test using the admitted Lake environment, without building."""
    source_arg = source.relative_to(ctx.repo).as_posix()
    completed = ctx.run(str(ctx.lake), "env", "lean", "--run", source_arg, *arguments, phase="execution", quiet=True)
    return completed.stdout, completed.stderr


def _programmatic_case(ctx, name: str, source: str | None, executable: str | None, arguments: tuple[str, ...]) -> None:
    if source is not None:
        stdout, _ = _lean_run(ctx, ctx.repo / source, *arguments)
    else:
        assert executable is not None
        binary = ctx.repo / ".lake" / "build" / "bin" / executable
        completed = ctx.run(str(ctx.lake), "env", str(binary), phase="execution", quiet=True)
        stdout = completed.stdout

    if name == "parallel-grind-batch":
        _validate_report("parallel-grind-batch", stdout, validate_parallel_grind_batch)
    elif name == "search-workload":
        _validate_report("search-workload", stdout, validate_search_workload)


def _validate_report(name: str, output: str, validator: Callable[[dict], None]) -> None:
    try:
        report = json.loads(output)
    except json.JSONDecodeError as error:
        raise ValueError(f"{name}: expected a JSON report on stdout; got {output!r}: {error}") from error
    if not isinstance(report, dict):
        raise TypeError(f"{name}: expected a JSON object, got {type(report).__name__}")
    validator(report)


def _interactive_case(ctx, name: str) -> None:
    source = ctx.repo / "tests" / "interactive" / f"{name}.lean"
    completed = ctx.run(
        str(ctx.lake),
        "env",
        "lean",
        "--run",
        "tests/lean/BeamTest/LSP/TestRunner.lean",
        source.relative_to(ctx.repo).as_posix(),
        phase="execution",
        quiet=True,
    )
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
            f"interactive golden mismatch for {source}\n{diff or '(content differs without line diff)'}"
        )


def _scenario_case(ctx, source: Path) -> None:
    _lean_run(ctx, ctx.repo / "tests/lean/BeamTest/LSP/ScenarioRunner.lean", source.relative_to(ctx.repo).as_posix())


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
    """Return the metadata, build, and old-shell LSP cases as runner steps."""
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
        source = ctx.repo / "tests/scenario" / f"{name}.scn"
        steps.append(
            Step(f"lsp.scenario.{name}", lambda source=source: _scenario_case(ctx, source), needs=("lsp.build",))
        )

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
