# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Unified multi-language linter (`uv run lint`).

Default mode silently applies safe Ruff fixes and formatting, then runs read-only checks across
Python (Ruff), Shell (ShellCheck + Bash 3.2 guard), Markdown (link & doc-map check), and Lean
static guards (daemon safety, task priority) with concise filtered output.

Pass `--check` for strictly read-only verification (also used by `beam-test lint` and CI).
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TARGETS = ("python", "shell", "markdown", "lean")
PYTHON_PATHS = ("tests", "scripts")

_RUFF_NOISE_RE = re.compile(
    r"^(?:"
    r"All checks passed!"
    r"|Found \d+ errors?\."
    r"|\[\*\] \d+ fixable with the `--fix` option"
    r"(?:\s*\(\d+ hidden fix(?:es)? can be enabled with the `--unsafe-fixes` option\))?\."
    r"|\d+ (?:unsafe )?fix(?:es)? available with .*"
    r"|No errors would be fixed.*"
    r")$"
)


@dataclass(frozen=True)
class CheckResult:
    name: str
    ok: bool
    output: str = ""


def filter_ruff_output(text: str) -> str:
    """Drop routine Ruff summary/hint footers while preserving all diagnostic lines."""
    lines = [line for line in text.splitlines() if line.strip() and not _RUFF_NOISE_RE.match(line.strip())]
    return "\n".join(lines)


def filter_ruff_format_output(text: str) -> str:
    """Keep actionable lines from `ruff format --check`."""
    lines = [
        line
        for line in text.splitlines()
        if line.strip() and not re.match(r"^\d+ files? (?:already formatted|left unchanged)$", line.strip())
    ]
    return "\n".join(lines)


def _run(
    command: Sequence[str], *, cwd: Path, env: dict[str, str] | None = None
) -> subprocess.CompletedProcess[str] | str:
    try:
        return subprocess.run(command, cwd=cwd, env=env, capture_output=True, text=True, check=False)
    except FileNotFoundError:
        return f"missing required tool {command[0]!r} on PATH"


def _combine(stdout: str, stderr: str) -> str:
    parts = [part.strip() for part in (stdout, stderr) if part.strip()]
    return "\n".join(parts)


def check_python(*, repo: Path = ROOT, check_only: bool = False, ruff: str = "ruff") -> CheckResult:
    """Run Ruff autofix/format (unless `check_only`), then report remaining Python lint issues."""
    if not check_only:
        fix = _run([ruff, "check", "--fix", "--quiet", *PYTHON_PATHS], cwd=repo)
        if isinstance(fix, str):
            return CheckResult("python", False, fix)
        if fix.returncode >= 2:
            return CheckResult("python", False, _combine(fix.stdout, fix.stderr) or f"ruff exited {fix.returncode}")

        fmt = _run([ruff, "format", "--quiet", *PYTHON_PATHS], cwd=repo)
        if isinstance(fmt, str):
            return CheckResult("python", False, fmt)
        if fmt.returncode != 0:
            return CheckResult(
                "python", False, _combine(fmt.stdout, fmt.stderr) or f"ruff format exited {fmt.returncode}"
            )

    diagnostics: list[str] = []
    ok = True

    lint = _run([ruff, "check", "--no-fix", "--output-format=concise", *PYTHON_PATHS], cwd=repo)
    if isinstance(lint, str):
        return CheckResult("python", False, lint)
    if lint.returncode != 0:
        ok = False
        filtered = filter_ruff_output(_combine(lint.stdout, lint.stderr))
        diagnostics.append(filtered or f"ruff check exited {lint.returncode}")

    if check_only:
        fmt_check = _run([ruff, "format", "--check", *PYTHON_PATHS], cwd=repo)
        if isinstance(fmt_check, str):
            return CheckResult("python", False, fmt_check)
        if fmt_check.returncode != 0:
            ok = False
            filtered_fmt = filter_ruff_format_output(_combine(fmt_check.stdout, fmt_check.stderr))
            diagnostics.append(filtered_fmt or f"ruff format --check exited {fmt_check.returncode}")

    return CheckResult("python", ok, "\n".join(part for part in diagnostics if part))


def check_shell(*, repo: Path = ROOT) -> CheckResult:
    """Run ShellCheck (concise gcc format) and the Bash 3.2 array guard via `scripts/lint-shell.sh`."""
    env = {**os.environ, "SHELLCHECK_FORMAT": "gcc"}
    result = _run(["bash", "scripts/lint-shell.sh"], cwd=repo, env=env)
    if isinstance(result, str):
        return CheckResult("shell", False, result)
    if result.returncode != 0:
        return CheckResult(
            "shell", False, _combine(result.stdout, result.stderr) or f"lint-shell.sh exited {result.returncode}"
        )
    return CheckResult("shell", True)


def check_markdown(*, repo: Path = ROOT) -> CheckResult:
    """Validate internal Markdown links and `docs/INDEX.md` map completeness."""
    result = _run(["bash", "scripts/check-markdown-links.sh"], cwd=repo)
    if isinstance(result, str):
        return CheckResult("markdown", False, result)
    if result.returncode != 0:
        return CheckResult(
            "markdown",
            False,
            _combine(result.stdout, result.stderr) or f"check-markdown-links.sh exited {result.returncode}",
        )
    return CheckResult("markdown", True)


def check_lean(*, repo: Path = ROOT) -> CheckResult:
    """Run static Lean guards (daemon safety and task priority)."""
    diagnostics: list[str] = []
    ok = True
    for script in ("scripts/check-daemon-safety.sh", "scripts/check-task-priority.sh"):
        result = _run(["bash", script], cwd=repo)
        if isinstance(result, str):
            ok = False
            diagnostics.append(result)
            continue
        if result.returncode != 0:
            ok = False
            diagnostics.append(_combine(result.stdout, result.stderr) or f"{script} exited {result.returncode}")
    return CheckResult("lean", ok, "\n".join(diagnostics))


def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(prog="lint", description=__doc__, allow_abbrev=False)
    parser.add_argument(
        "--check",
        action="store_true",
        help="Read-only mode: skip Ruff auto-fix/format and require files to already be formatted.",
    )
    parser.add_argument(
        "targets",
        nargs="*",
        choices=TARGETS,
        metavar="TARGET",
        help=f"Optional subset of {', '.join(TARGETS)} (default: all).",
    )
    args = parser.parse_args(argv)
    if len(set(args.targets)) != len(args.targets):
        parser.error("name each target once")
    return args


def run_lint(
    targets: Sequence[str] = TARGETS, *, check_only: bool = False, repo: Path = ROOT, ruff: str = "ruff"
) -> list[CheckResult]:
    selected = tuple(targets) if targets else TARGETS
    dispatch = {
        "python": lambda: check_python(repo=repo, check_only=check_only, ruff=ruff),
        "shell": lambda: check_shell(repo=repo),
        "markdown": lambda: check_markdown(repo=repo),
        "lean": lambda: check_lean(repo=repo),
    }
    return [dispatch[name]() for name in selected]


def main(argv: Sequence[str] | None = None) -> int:
    args = parse_args(argv)
    results = run_lint(args.targets, check_only=args.check)
    failed = [result for result in results if not result.ok]
    for result in failed:
        print(f"=== {result.name} ===")
        if result.output:
            print(result.output)
    if failed:
        passed_count = len(results) - len(failed)
        names = ", ".join(result.name for result in failed)
        print(f"lint: {len(failed)} failed ({names}), {passed_count} passed", file=sys.stderr)
        return 1
    print(f"lint: {len(results)}/{len(results)} checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
