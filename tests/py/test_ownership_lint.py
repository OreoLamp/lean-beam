# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Unit tests for the local-only ownership-map lint (`tests/beam_test/ownership_lint.py`)."""

from __future__ import annotations

import pytest
from beam_test import REPO_ROOT, ownership_lint
from beam_test.lint import CHECKS

pytestmark = pytest.mark.unit

MAP = """# Map

| Contract | Target owner | Current owner | Evidence |
| --- | --- | --- | --- |
| Wire codecs | `lean.pure` | `lean.pure` (`broker.{a,b}`), `cli.args` | — |
| Harness helpers | `python.unit` | `pytest -m unit` (`test_a.py`), `tests/x.sh` | — |
| Planned contract | Phase 2 | — | — |
| Ghosts | — | `ghost.case`, `test_gone.py`, prose `run_thing` | — |
| Manual | — | Explicit invocation | — |

| Not an ownership table |
| --- |
| `missing.step` |
"""


def test_ownership_checks_both_directions(tmp_path):
    for relative in ("tests/py/test_a.py", "tests/py/test_b.py", "tests/x.sh"):
        (tmp_path / relative).parent.mkdir(parents=True, exist_ok=True)
        (tmp_path / relative).write_text("", encoding="utf-8")
    steps = {"lean.pure", "python.unit", "python.component"}
    cases = {"broker.a", "broker.b", "broker.c", "cli.args.root"}
    assert ownership_lint.ownership_failures(MAP, tmp_path, steps, cases) == [
        "review/OWNERSHIP_MAP.md:8: `ghost.case` names no runner step, case or file (Ghosts)",
        "review/OWNERSHIP_MAP.md:8: `test_gone.py` names no runner step, case or file (Ghosts)",
        "review/OWNERSHIP_MAP.md:8: Current owner names no runner step, case or file (Ghosts)",
        "review/OWNERSHIP_MAP.md:9: Current owner names no runner step, case or file (Manual)",
        "review/OWNERSHIP_MAP.md: no row's Current owner names runner step `python.component`",
        "review/OWNERSHIP_MAP.md: no row's Current owner names beam-fast-test case `broker.c`",
        "review/OWNERSHIP_MAP.md: no row's Current owner names tests/py module `test_b.py`",
    ]


def test_runner_steps_compose_every_suite_without_running_any():
    steps = ownership_lint.runner_steps(REPO_ROOT)
    # `slow.install-lock` is declared only when `install` is not also selected.
    assert {"lean.runtime", "python.component", "slow.install-lock", "lsp.programmatic.request-surface"} <= steps


def test_a_missing_map_fails_and_beam_test_never_runs_the_check(tmp_path):
    result = ownership_lint.check_ownership(repo=tmp_path)
    assert (
        not result.ok
        and result.output == f"{ownership_lint.MAP} is missing; this local-only check needs the review map"
    )
    assert CHECKS["ownership"] is ownership_lint.check_ownership
    assert "ownership" not in (REPO_ROOT / "tests/beam_test/cli.py").read_text(encoding="utf-8")
