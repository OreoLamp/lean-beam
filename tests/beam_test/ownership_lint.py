# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Local-only `ownership` lint: `review/OWNERSHIP_MAP.md` and the runner agree in both directions.

The map lives in gitignored `review/`, so `uv run lint` runs this check but the `beam-test` lint
steps (and CI) do not. Self-contained on purpose: removing it means deleting this module, its test,
and its one `CHECKS` entry in `lint.py`.

Every runner step, `beam-fast-test` case and `tests/py` module must be named by some row's
**Current owner** cell, and every step, case or file such a cell names must exist. A cell names
items with backticked tokens: dotted ids match exactly, as a `--filter`-style prefix, or as a glob
(with `{a,b}` alternatives); `pytest -m TIER` and `beam-fast-test --suite SUITE` name their steps;
`.py`, `.sh` and `.lean` tokens name `tests/py` modules or files. Other code spans are prose. `—` marks an unowned row.
"""

from __future__ import annotations

import fnmatch
import itertools
import os
import re
import subprocess
import tempfile
from pathlib import Path

MAP = Path("review/OWNERSHIP_MAP.md")
FAST_TEST = Path(".lake/build/bin") / ("beam-fast-test" + (".exe" if os.name == "nt" else ""))
_DOTTED = re.compile(r"[a-z0-9][a-z0-9-]*(?:\.[a-z0-9*{},-]+)+")
_FILE_BASES = ("", "tests", "tests/lean", "tests/py", "scripts")
_ALIASES = ((re.compile(r"pytest -m (\w+)"), "python.{}"), (re.compile(r"beam-fast-test --suite (\w+)"), "lean.{}"))


def _cells(line: str) -> list[str]:
    """Split one table row on `|` outside code spans."""
    cells, current, in_code = [], "", False
    for character in line.strip().strip("|"):
        if character == "`":
            in_code = not in_code
        if character == "|" and not in_code:
            cells.append(current.strip())
            current = ""
        else:
            current += character
    return [*cells, current.strip()]


def current_owner_rows(text: str) -> list[tuple[int, str, str]]:
    """`(line, contract, Current owner cell)` for every row of every table that has that column."""
    rows, column = [], None
    for line_no, line in enumerate(text.splitlines(), start=1):
        if not line.startswith("|"):
            column = None
            continue
        cells = _cells(line)
        if column is None:
            column = cells.index("Current owner") if "Current owner" in cells else -1
        elif column >= 0 and not set(line) <= set("|- "):
            rows.append((line_no, cells[0], cells[column]))
    return rows


def _expand(token: str) -> list[str]:
    parts = re.split(r"\{([^{}]*)\}", token)
    options = [part.split(",") if index % 2 else [part] for index, part in enumerate(parts)]
    return ["".join(choice) for choice in itertools.product(*options)]


def _matches(pattern: str, name: str) -> bool:
    return fnmatch.fnmatchcase(name, pattern) or name.startswith(pattern + ".")


def runner_steps(repo: Path) -> set[str]:
    """Every step each suite declares, composed without running any (as `test_suite_runner` does).

    Composing each suite alone as well as `all` finds steps that only a narrower selection declares.
    """
    from beam_test import cli

    class Recorder:
        def __init__(self):
            self.names: set[str] = set()

        def execute(self, steps):
            self.names.update(step.name for step in steps)

    recorder = Recorder()

    for suite in cli.SUITES:
        with tempfile.TemporaryDirectory(prefix="beam-ownership-") as scratch:
            cli._run_selected(recorder, [suite], None, repo, Path(scratch), {})
    return recorder.names


def fast_test_cases(repo: Path) -> set[str] | str:
    """Case ids from the built `beam-fast-test --list`, or why they cannot be read."""
    try:
        current = subprocess.run(
            ["lake", "build", "--no-build", "beam-fast-test"], cwd=repo, capture_output=True, check=False
        )
    except FileNotFoundError:
        return "missing required tool 'lake' on PATH"
    if current.returncode != 0:
        return "beam-fast-test is missing or out of date; run `lake build beam-fast-test` to list its cases"
    listed = subprocess.run([repo / FAST_TEST, "--list"], cwd=repo, capture_output=True, text=True, check=False)
    if listed.returncode != 0:
        return f"{FAST_TEST} --list exited {listed.returncode}: {listed.stderr.strip()}"
    return {line.split()[1] for line in listed.stdout.splitlines() if line.strip()}


def ownership_failures(text: str, repo: Path, steps: set[str], cases: set[str]) -> list[str]:
    modules = {path.name for path in (repo / "tests/py").glob("test_*.py")}
    named_items = steps | cases
    covered: set[str] = set()
    failures = []
    for line_no, contract, cell in current_owner_rows(text):
        if cell == "—":
            continue
        resolved = False
        for token in re.findall(r"`([^`]+)`", cell):
            for pattern, step in _ALIASES:
                if match := pattern.fullmatch(token):
                    token = step.format(match.group(1))
            if token.endswith((".py", ".sh", ".lean")):
                found = {name for name in modules for option in _expand(token) if fnmatch.fnmatchcase(name, option)}
                exists = found or all(
                    any((repo / base / option).is_file() for base in _FILE_BASES) for option in _expand(token)
                )
                covered |= found
            elif token in steps or any(_DOTTED.fullmatch(option) for option in _expand(token)):
                found = {item for item in named_items for option in _expand(token) if _matches(option, item)}
                exists = bool(found)
                covered |= found
            else:
                continue
            resolved |= bool(exists)
            if not exists:
                failures.append(f"{MAP}:{line_no}: `{token}` names no runner step, case or file ({contract})")
        if not resolved:
            failures.append(f"{MAP}:{line_no}: Current owner names no runner step, case or file ({contract})")
    for kind, items in (("runner step", steps), ("beam-fast-test case", cases), ("tests/py module", modules)):
        failures += [f"{MAP}: no row's Current owner names {kind} `{item}`" for item in sorted(items - covered)]
    return failures


def check_ownership(*, repo: Path, **_options):
    from beam_test.lint import CheckResult

    if not (repo / MAP).is_file():
        return CheckResult("ownership", False, f"{MAP} is missing; this local-only check needs the review map")
    cases = fast_test_cases(repo)
    if isinstance(cases, str):
        return CheckResult("ownership", False, cases)
    failures = ownership_failures((repo / MAP).read_text(encoding="utf-8"), repo, runner_steps(repo), cases)
    return CheckResult("ownership", not failures, "\n".join(failures))
