# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Assertions for the JSON reports emitted by the LSP workload tests."""

from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import Any


def _require(condition: bool, label: str, actual: Any) -> None:
    if not condition:
        raise ValueError(f"{label}: unexpected value {actual!r}")


def _equal(report: dict[str, Any], key: str, expected: Any, *, label: str | None = None) -> None:
    actual = report.get(key)
    _require(type(actual) is type(expected) and actual == expected, label or key, actual)


def _minimum(report: dict[str, Any], key: str, minimum: int, *, label: str | None = None) -> None:
    actual = report.get(key)
    _require(type(actual) is int and actual >= minimum, label or key, actual)


def validate_parallel_grind_batch(report: dict[str, Any]) -> None:
    """Check the independently expected parallel-grind workload result."""
    _equal(report, "kind", "parallelGrindBatchReport")
    _equal(report, "fixture", "tests/scenario/docs/ParallelGrind10.lean")
    _equal(report, "todoSorryCount", 100)
    _equal(report, "declarationSorryDiagnosticCount", 10)
    _equal(report, "remainingSorryDiagnosticCount", 0)
    _minimum(report, "runAtBatchWallTimeUs", 0)
    _minimum(report, "changeBatchILeansWallTimeUs", 0)
    _equal(report, "saveReady", True)
    _equal(report, "saveReadyReason", "ok")


def validate_search_workload(report: dict[str, Any]) -> None:
    """Check the independently expected search-workload result."""
    _equal(report, "kind", "searchWorkloadReport")
    _equal(report, "fixture", "tests/scenario/docs/MctsProof.lean")
    _equal(report, "playoutsRequested", 48)
    _equal(report, "playoutsCompleted", 48)
    _equal(report, "solvedPlayouts", 48)
    _minimum(report, "rootGoalCount", 1)
    _minimum(report, "avgStepsPerPlayout", 2)
    _minimum(report, "maxStepsPerPlayout", 3)

    ops = report.get("ops")
    _require(isinstance(ops, dict), "ops", ops)
    mint = ops.get("mint")
    _require(isinstance(mint, dict), "ops.mint", mint)
    _equal(mint, "count", 1, label="ops.mint.count")
    for name, minimum in (("branchSuccess", 48), ("linearSuccess", 48), ("failureProbe", 10), ("release", 49)):
        entry = ops.get(name)
        _require(isinstance(entry, dict), f"ops.{name}", entry)
        _minimum(entry, "count", minimum, label=f"ops.{name}.count")

    histogram = report.get("goalHistogram")
    _require(isinstance(histogram, list), "goalHistogram", histogram)
    for entry in histogram:
        _require(isinstance(entry, dict), "goalHistogram entry", entry)
        _minimum(entry, "goals", 0, label="goalHistogram.goals")
        _minimum(entry, "count", 1, label="goalHistogram.count")
    _require(any(entry["goals"] == 0 for entry in histogram), "goalHistogram zero-goal bucket", histogram)
    _minimum(report, "totalWallTimeUs", 0)


def _load_report(path: str) -> dict[str, Any]:
    try:
        with Path(path).open(encoding="utf-8") as handle:
            report = json.load(handle)
    except (OSError, json.JSONDecodeError) as error:
        raise ValueError(f"could not read LSP report {path}: {error}") from error
    if not isinstance(report, dict):
        raise TypeError(f"LSP report {path} must contain a JSON object")
    return report


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    validators = {"parallel-grind-batch": validate_parallel_grind_batch, "search-workload": validate_search_workload}
    if len(args) != 2 or args[0] not in validators:
        print("usage: lsp_reports.py {parallel-grind-batch|search-workload} REPORT", file=sys.stderr)
        return 2
    try:
        validators[args[0]](_load_report(args[1]))
    except (TypeError, ValueError) as error:
        print(f"LSP report check failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
