# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Validate the report produced by the LSP suite's fixed search workload."""

from __future__ import annotations

from typing import Any

from .json_wire import decode_json, same_json_scalar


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
