# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

from __future__ import annotations

import json

import pytest
from beam_test.lsp_reports import validate_search_workload

pytestmark = pytest.mark.unit


@pytest.fixture
def search_workload_report():
    return {
        "kind": "searchWorkloadReport",
        "fixture": "tests/scenario/docs/MctsProof.lean",
        "playoutsRequested": 48,
        "baseSeed": 20260321,
        "rootGoalCount": 1,
        "avgStepsPerPlayout": 2,
        "maxStepsPerPlayout": 3,
        "ops": {
            "mint": {"count": 1},
            "branchSuccess": {"count": 48},
            "linearSuccess": {"count": 624},
            "failureProbe": {"count": 10},
            "release": {"count": 49},
        },
        "goalHistogram": [{"goals": 0, "count": 1}],
        "totalWallTimeUs": 0,
    }


def test_search_workload_keeps_report_contract_and_accepts_zero_timing(search_workload_report):
    validate_search_workload(json.dumps(search_workload_report))


@pytest.mark.parametrize(
    ("output", "error"),
    [("", "invalid JSON on stdout"), ("{}\n{}", "invalid JSON on stdout"), ("[]", "expected a JSON object")],
)
def test_search_workload_requires_one_json_object_on_stdout(output, error):
    with pytest.raises(ValueError, match=error):
        validate_search_workload(output)


@pytest.mark.parametrize("value", [True, False, -1, 1.0, "1", None])
def test_search_workload_rejects_invalid_timing(search_workload_report, value):
    search_workload_report["totalWallTimeUs"] = value
    with pytest.raises(ValueError, match="totalWallTimeUs"):
        validate_search_workload(json.dumps(search_workload_report))


@pytest.mark.parametrize(
    ("path", "value"),
    [
        ("kind", "unexpectedReport"),
        ("fixture", "tests/scenario/docs/BranchProof.lean"),
        ("playoutsRequested", 47),
        ("baseSeed", 20260311),
        ("rootGoalCount", 0),
        ("avgStepsPerPlayout", 1),
        ("maxStepsPerPlayout", 2),
    ],
)
def test_search_workload_preserves_top_level_behavioral_assertions(search_workload_report, path, value):
    search_workload_report[path] = value
    with pytest.raises(ValueError, match=path):
        validate_search_workload(json.dumps(search_workload_report))


@pytest.mark.parametrize(
    ("operation", "count"),
    [
        ("mint", 0),
        ("mint", 2),
        ("mint", True),
        ("branchSuccess", 47),
        ("linearSuccess", 611),
        ("linearSuccess", 625),
        ("failureProbe", 9),
        ("release", 48),
    ],
)
def test_search_workload_preserves_operation_count_assertions(search_workload_report, operation, count):
    search_workload_report["ops"][operation]["count"] = count
    with pytest.raises(ValueError, match=rf"^ops\.{operation}\.count:"):
        validate_search_workload(json.dumps(search_workload_report))


@pytest.mark.parametrize(
    ("bucket", "error"),
    [
        ({"goals": 1, "count": 1}, "goalHistogram zero-goal bucket"),
        ({"goals": False, "count": 1}, r"goalHistogram\.goals"),
        ({"goals": 0, "count": 0}, r"goalHistogram\.count"),
    ],
)
def test_search_workload_requires_observed_zero_goal_bucket(search_workload_report, bucket, error):
    search_workload_report["goalHistogram"] = [bucket]
    with pytest.raises(ValueError, match=error):
        validate_search_workload(json.dumps(search_workload_report))
