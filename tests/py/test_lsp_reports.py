# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

from __future__ import annotations

from copy import deepcopy

import pytest
from beam_test.lsp_reports import validate_parallel_grind_batch, validate_search_workload

pytestmark = pytest.mark.unit


@pytest.fixture
def parallel_grind_report():
    return {
        "kind": "parallelGrindBatchReport",
        "fixture": "tests/scenario/docs/ParallelGrind10.lean",
        "todoSorryCount": 100,
        "declarationSorryDiagnosticCount": 10,
        "remainingSorryDiagnosticCount": 0,
        "runAtBatchWallTimeUs": 0,
        "changeBatchILeansWallTimeUs": 23,
        "saveReady": True,
        "saveReadyReason": "ok",
    }


@pytest.fixture
def search_workload_report():
    return {
        "kind": "searchWorkloadReport",
        "fixture": "tests/scenario/docs/MctsProof.lean",
        "playoutsRequested": 48,
        "playoutsCompleted": 48,
        "solvedPlayouts": 48,
        "rootGoalCount": 1,
        "avgStepsPerPlayout": 2,
        "maxStepsPerPlayout": 3,
        "ops": {
            "mint": {"count": 1},
            "branchSuccess": {"count": 48},
            "linearSuccess": {"count": 48},
            "failureProbe": {"count": 10},
            "release": {"count": 49},
        },
        "goalHistogram": [{"goals": 0, "count": 1}],
        "totalWallTimeUs": 0,
    }


def test_parallel_grind_batch_keeps_report_contract_and_accepts_zero_timing(parallel_grind_report):
    validate_parallel_grind_batch(parallel_grind_report)


@pytest.mark.parametrize("value", [True, False, -1, 1.0, "1", None])
@pytest.mark.parametrize("field", ["runAtBatchWallTimeUs", "changeBatchILeansWallTimeUs"])
def test_parallel_grind_batch_rejects_invalid_timing(parallel_grind_report, field, value):
    report = deepcopy(parallel_grind_report)
    report[field] = value
    with pytest.raises(ValueError, match=field):
        validate_parallel_grind_batch(report)


def test_search_workload_keeps_report_contract_and_accepts_zero_timing(search_workload_report):
    validate_search_workload(search_workload_report)


@pytest.mark.parametrize("value", [True, False, -1, 1.0, "1", None])
def test_search_workload_rejects_invalid_timing(search_workload_report, value):
    report = deepcopy(search_workload_report)
    report["totalWallTimeUs"] = value
    with pytest.raises(ValueError, match="totalWallTimeUs"):
        validate_search_workload(report)


@pytest.mark.parametrize(
    ("path", "value"),
    [
        ("todoSorryCount", 99),
        ("declarationSorryDiagnosticCount", 9),
        ("remainingSorryDiagnosticCount", 1),
        ("saveReady", False),
        ("saveReady", 1),
        ("saveReadyReason", "not-ready"),
    ],
)
def test_parallel_grind_batch_preserves_behavioral_assertions(parallel_grind_report, path, value):
    report = deepcopy(parallel_grind_report)
    report[path] = value
    with pytest.raises(ValueError, match=path):
        validate_parallel_grind_batch(report)


@pytest.mark.parametrize(
    ("path", "value"),
    [
        ("playoutsRequested", 47),
        ("playoutsCompleted", 47),
        ("solvedPlayouts", 47),
        ("rootGoalCount", 0),
        ("avgStepsPerPlayout", 1),
        ("maxStepsPerPlayout", 2),
    ],
)
def test_search_workload_preserves_top_level_behavioral_assertions(search_workload_report, path, value):
    report = deepcopy(search_workload_report)
    report[path] = value
    with pytest.raises(ValueError, match=path):
        validate_search_workload(report)


@pytest.mark.parametrize(
    ("operation", "count"),
    [
        ("mint", 0),
        ("mint", 2),
        ("mint", True),
        ("branchSuccess", 47),
        ("linearSuccess", 47),
        ("failureProbe", 9),
        ("release", 48),
    ],
)
def test_search_workload_preserves_operation_count_assertions(search_workload_report, operation, count):
    report = deepcopy(search_workload_report)
    report["ops"][operation]["count"] = count
    with pytest.raises(ValueError, match=rf"^ops\.{operation}\.count:"):
        validate_search_workload(report)


@pytest.mark.parametrize(
    ("bucket", "error"),
    [
        ({"goals": 1, "count": 1}, "goalHistogram zero-goal bucket"),
        ({"goals": False, "count": 1}, r"goalHistogram\.goals"),
        ({"goals": 0, "count": 0}, r"goalHistogram\.count"),
    ],
)
def test_search_workload_requires_observed_zero_goal_bucket(search_workload_report, bucket, error):
    report = deepcopy(search_workload_report)
    report["goalHistogram"] = [bucket]
    with pytest.raises(ValueError, match=error):
        validate_search_workload(report)
