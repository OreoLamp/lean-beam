# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Unit tests for the unified `uv run lint` runner (`tests/beam_test/lint.py`)."""

from __future__ import annotations

import json
import sys
from pathlib import Path

import pytest
from beam_test import lint

pytestmark = pytest.mark.unit


def _make_fake_ruff(tmp_path: Path, body: str) -> tuple[str, Path]:
    log = tmp_path / "ruff-calls.jsonl"
    script = tmp_path / "fake-ruff"
    script.write_text(
        f"#!{sys.executable}\n"
        "import json, pathlib, sys\n"
        f"log = pathlib.Path({str(log)!r})\n"
        "with log.open('a', encoding='utf-8') as handle:\n"
        "    handle.write(json.dumps(sys.argv[1:]) + '\\n')\n"
        f"{body}\n",
        encoding="utf-8",
    )
    script.chmod(0o755)
    return str(script), log


def _read_calls(log: Path) -> list[list[str]]:
    return [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]


def test_filter_ruff_output_strips_summary_footers_and_keeps_diagnostics():
    raw = (
        "tests/a.py:10:5: F821 Undefined name `foo`\n"
        "tests/b.py:20:1: B905 `zip()` without an explicit `strict=` parameter\n"
        "Found 2 errors.\n"
        "[*] 1 fixable with the `--fix` option (1 hidden fixes can be enabled with the `--unsafe-fixes` option).\n"
        "1 unsafe fix available with `--fix --unsafe-fixes`.\n"
    )
    assert lint.filter_ruff_output(raw) == (
        "tests/a.py:10:5: F821 Undefined name `foo`\n"
        "tests/b.py:20:1: B905 `zip()` without an explicit `strict=` parameter"
    )
    assert lint.filter_ruff_output("All checks passed!\n") == ""


def test_filter_ruff_format_output_keeps_reformat_paths():
    raw = "Would reformat: tests/a.py\n1 file would be reformatted, 107 files already formatted\n"
    assert lint.filter_ruff_format_output(raw) == (
        "Would reformat: tests/a.py\n1 file would be reformatted, 107 files already formatted"
    )
    assert lint.filter_ruff_format_output("108 files already formatted\n") == ""


def test_default_mode_fixes_silently_then_reports_remaining_errors(tmp_path):
    ruff, log = _make_fake_ruff(
        tmp_path,
        "args = sys.argv[1:]\n"
        "if args[:2] == ['check', '--fix']:\n"
        "    print('Fixed 2 errors (1 remaining).')\n"
        "    sys.exit(1)\n"
        "if args[:1] == ['format']:\n"
        "    print('1 file reformatted')\n"
        "    sys.exit(0)\n"
        "if args[:2] == ['check', '--no-fix']:\n"
        "    print('tests/x.py:3:1: F821 Undefined name `bar`')\n"
        "    print('Found 1 error.')\n"
        "    sys.exit(1)\n"
        "sys.exit(99)\n",
    )
    result = lint.check_python(repo=tmp_path, check_only=False, ruff=ruff)
    assert not result.ok
    assert result.output == "tests/x.py:3:1: F821 Undefined name `bar`"
    assert "Fixed 2 errors" not in result.output
    assert "reformatted" not in result.output
    assert _read_calls(log) == [
        ["check", "--fix", "--quiet", "tests", "scripts"],
        ["format", "--quiet", "tests", "scripts"],
        ["check", "--no-fix", "--output-format=concise", "tests", "scripts"],
    ]


def test_default_mode_surfaces_ruff_crash_on_fix_pass(tmp_path):
    ruff, log = _make_fake_ruff(
        tmp_path, "print('ruff failed: invalid pyproject.toml', file=sys.stderr)\nsys.exit(2)\n"
    )
    result = lint.check_python(repo=tmp_path, check_only=False, ruff=ruff)
    assert not result.ok
    assert "invalid pyproject.toml" in result.output
    assert _read_calls(log) == [["check", "--fix", "--quiet", "tests", "scripts"]]


def test_check_mode_never_mutates_and_checks_format(tmp_path):
    ruff, log = _make_fake_ruff(
        tmp_path,
        "args = sys.argv[1:]\n"
        "if args[:2] == ['check', '--no-fix']:\n"
        "    print('All checks passed!')\n"
        "    sys.exit(0)\n"
        "if args[:2] == ['format', '--check']:\n"
        "    print('Would reformat: tests/a.py')\n"
        "    sys.exit(1)\n"
        "sys.exit(99)\n",
    )
    result = lint.check_python(repo=tmp_path, check_only=True, ruff=ruff)
    assert not result.ok
    assert result.output == "Would reformat: tests/a.py"
    assert _read_calls(log) == [
        ["check", "--no-fix", "--output-format=concise", "tests", "scripts"],
        ["format", "--check", "tests", "scripts"],
    ]


def test_missing_ruff_reports_clear_error(tmp_path):
    result = lint.check_python(repo=tmp_path, check_only=True, ruff=str(tmp_path / "no-such-ruff"))
    assert not result.ok
    assert "missing required tool" in result.output


def test_main_runs_all_selected_targets_and_prints_only_failures(monkeypatch, capsys):
    seen: list[str] = []

    def fake_run_lint(targets, *, check_only):
        seen.extend(targets)
        assert check_only is True
        return [
            lint.CheckResult("python", False, "tests/a.py:1:1: F401 unused"),
            lint.CheckResult("shell", True),
            lint.CheckResult("markdown", False, "broken link in docs/A.md"),
        ]

    monkeypatch.setattr(lint, "run_lint", fake_run_lint)
    assert lint.main(["--check", "python", "shell", "markdown"]) == 1
    captured = capsys.readouterr()
    assert seen == ["python", "shell", "markdown"]
    assert "=== python ===\ntests/a.py:1:1: F401 unused" in captured.out
    assert "=== markdown ===\nbroken link in docs/A.md" in captured.out
    assert "=== shell ===" not in captured.out
    assert "lint: 2 failed (python, markdown), 1 passed" in captured.err


def test_parse_args_rejects_duplicate_targets():
    with pytest.raises(SystemExit) as error:
        lint.parse_args(["python", "python"])
    assert error.value.code == 2
