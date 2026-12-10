# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Unified multi-language linter (`uv run lint`).

Default mode silently applies safe Ruff fixes and formatting, then runs read-only checks across
Python (Ruff), Shell (ShellCheck + Bash 3.2 guard), Markdown (link & doc-map check), Lean
static guards (daemon safety, task priority), and test-structure guards for `tests/lean/` and
`tests/py/`, with concise filtered output. `CHECKS` is the one table that both this command and
the `beam-test` lint steps run.

Pass `--check` for strictly read-only verification (also used by `beam-test lint` and CI).
"""

from __future__ import annotations

import argparse
import ast
import functools
import html
import os
import re
import subprocess
import sys
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import unquote

from beam_test import REPO_ROOT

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
    command: Sequence[str], *, cwd: Path, env: dict[str, str] | None = None, timeout: float = 300
) -> subprocess.CompletedProcess[str] | str:
    try:
        return subprocess.run(command, cwd=cwd, env=env, capture_output=True, text=True, check=False, timeout=timeout)
    except FileNotFoundError:
        return f"missing required tool {command[0]!r} on PATH"
    except subprocess.TimeoutExpired:
        return f"{command[0]!r} did not finish within {timeout:g}s"


def _dev_tool(name: str) -> str:
    """Prefer the tool installed beside this interpreter (a locked dev dependency) over `PATH`."""
    sibling = Path(sys.executable).parent / (name + (".exe" if os.name == "nt" else ""))
    return str(sibling) if sibling.is_file() else name


def _combine(stdout: str, stderr: str) -> str:
    parts = [part.strip() for part in (stdout, stderr) if part.strip()]
    return "\n".join(parts)


def check_python(
    *, repo: Path = REPO_ROOT, check_only: bool = False, ruff: str | None = None, **_options
) -> CheckResult:
    """Run Ruff autofix/format (unless `check_only`), then report remaining Python lint issues."""
    ruff = ruff or _dev_tool("ruff")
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


SHELL_GLOBS = ("scripts/*.sh", "scripts/lean-beam", "scripts/lean-beam-search", "tests/*.sh", "tests/lib/*.sh")
_SAFE_ARRAY_RE = re.compile(r'\$\{([A-Za-z_][A-Za-z0-9_]*)\[@\]\+"\$\{\1\[@\]\}"\}')
_RAW_ARRAY_RE = re.compile(r"\$\{[A-Za-z_][A-Za-z0-9_]*\[@\]\}")


def bash32_array_violations(paths: Sequence[Path], repo: Path) -> list[str]:
    """Raw `${array[@]}` expansions, which trip `set -u` on an empty array under macOS's Bash 3.2."""
    failures = []
    for path in paths:
        for line_no, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            safe_spans = [match.span() for match in _SAFE_ARRAY_RE.finditer(line)]
            for match in _RAW_ARRAY_RE.finditer(line):
                if not any(start <= match.start() and match.end() <= end for start, end in safe_spans):
                    failures.append(f"{path.relative_to(repo).as_posix()}:{line_no}: {match.group(0)}")
    return failures


def check_shell(*, repo: Path = REPO_ROOT, shellcheck: str | None = None, **_options) -> CheckResult:
    """Run ShellCheck (concise gcc format) and the Bash 3.2 array guard on the remaining shell scripts."""
    paths = sorted({path for pattern in SHELL_GLOBS for path in repo.glob(pattern) if path.is_file()})
    if not paths:
        return CheckResult("shell", True)
    diagnostics = []
    shellcheck = shellcheck or _dev_tool("shellcheck")
    result = _run([shellcheck, "-x", "-f", "gcc", *(str(path.relative_to(repo)) for path in paths)], cwd=repo)
    if isinstance(result, str):
        return CheckResult("shell", False, result)
    if result.returncode != 0:
        diagnostics.append(_combine(result.stdout, result.stderr) or f"shellcheck exited {result.returncode}")
    if violations := bash32_array_violations(paths, repo):
        diagnostics += [
            *violations,
            'Shell scripts must not use raw "${array[@]}" expansions: macOS ships Bash 3.2, where an empty array '
            'still trips `set -u`. Use the Bash-3.2-safe form "${array[@]+"${array[@]}"}".',
        ]
    return CheckResult("shell", not diagnostics, "\n".join(diagnostics))


_LINK_RE = re.compile(r"(?<!!)\[[^\]\n]+\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
_SCHEME_RE = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]*:")
_REPO_BLOB_RE = re.compile(
    r"https://github\.com/(?:OreoLamp/lean-beam/blob/mcp-redesign|leanprover/lean-beam/blob/main)/([^)\s\"'<>`]+)"
)


def _heading_slug(heading: str) -> str:
    heading = html.unescape(re.sub(r"<[^>]*>", "", heading)).replace("`", "").lower()
    heading = "".join(
        character for character in heading if character.isalnum() or character.isspace() or character in "-_"
    )
    return re.sub(r"\s", "-", heading.strip())


def _markdown_anchors(path: Path) -> frozenset[str]:
    anchors: set[str] = set()
    slug_counts: dict[str, int] = {}
    fence: tuple[str, int] | None = None
    for line in path.read_text(encoding="utf-8").splitlines():
        if fence_match := re.match(r"^\s*(`{3,}|~{3,})", line):
            marker = fence_match.group(1)
            if fence is None:
                fence = (marker[0], len(marker))
            elif marker[0] == fence[0] and len(marker) >= fence[1]:
                fence = None
            continue
        if fence is not None:
            continue
        heading_match = re.match(r"^\s{0,3}#{1,6}\s+(.+?)\s*#*\s*$", line)
        if not heading_match or not (slug := _heading_slug(heading_match.group(1))):
            continue
        count = slug_counts.get(slug, 0)
        anchors.add(slug if count == 0 else f"{slug}-{count}")
        slug_counts[slug] = count + 1
    return frozenset(anchors)


def _tracked(repo: Path, *patterns: str) -> list[str]:
    return subprocess.run(
        ["git", "ls-files", *patterns], cwd=repo, capture_output=True, text=True, check=True
    ).stdout.splitlines()


def markdown_failures(repo: Path, md_files: Sequence[str], lean_files: Sequence[str]) -> list[str]:
    """Broken internal links and anchors, repo GitHub URLs, payload escapes, and `docs/INDEX.md` map gaps."""
    repo = repo.resolve()
    skill_payload = repo / "skills" / "lean-beam"
    failures: list[str] = []
    # Cached per call, so a later call sees edited files.
    anchors_of = functools.cache(_markdown_anchors)

    def check_repo_target(source: str, raw_target: str, repo_rel: str) -> None:
        target_text, separator, raw_anchor = repo_rel.partition("#")
        dest = (repo / unquote(target_text.split("?", 1)[0]).rstrip(".,;:")).resolve(strict=False)
        if not dest.is_relative_to(repo):
            failures.append(f"{source}: GitHub URL leaves repository: {raw_target}")
        elif not dest.exists():
            failures.append(f"{source}: missing GitHub URL target: {raw_target}")
        elif separator and raw_anchor and dest.suffix.lower() == ".md":
            anchor = unquote(raw_anchor).rstrip(".,;:")
            if anchor and anchor not in anchors_of(dest):
                failures.append(f"{source}: missing GitHub URL anchor: {raw_target}")

    for rel in md_files:
        path = repo / rel
        if not path.exists():
            continue
        for match in _LINK_RE.finditer(path.read_text(encoding="utf-8")):
            raw_target = match.group(1).strip()
            if raw_target.startswith("<") and raw_target.endswith(">"):
                raw_target = raw_target[1:-1]
            if not raw_target:
                continue
            if gh_match := _REPO_BLOB_RE.fullmatch(raw_target):
                check_repo_target(rel, raw_target, gh_match.group(1))
                continue
            if raw_target.startswith("//") or _SCHEME_RE.match(raw_target):
                continue
            target_text, separator, raw_anchor = raw_target.partition("#")
            target = unquote(target_text.split("?", 1)[0])
            if not target:
                dest = path
            elif target.startswith("/"):
                dest = repo / target.lstrip("/")
            else:
                dest = path.parent / target
            dest = dest.resolve(strict=False)
            if path.is_relative_to(skill_payload) and (
                target.startswith("/") or not dest.is_relative_to(skill_payload)
            ):
                failures.append(f"{rel}: link leaves installed skill payload: {raw_target}")
            elif not dest.is_relative_to(repo):
                failures.append(f"{rel}: link leaves repository: {raw_target}")
            elif not dest.exists():
                failures.append(f"{rel}: missing link target: {raw_target}")
            elif (
                separator
                and raw_anchor
                and dest.suffix.lower() == ".md"
                and unquote(raw_anchor) not in anchors_of(dest)
            ):
                failures.append(f"{rel}: missing markdown anchor: {raw_target}")

    # Repo-internal GitHub URLs embedded in Lean sources (for example error guidance).
    for rel in lean_files:
        if (path := repo / rel).exists():
            for match in _REPO_BLOB_RE.finditer(path.read_text(encoding="utf-8")):
                check_repo_target(rel, match.group(0), match.group(1))

    # Every tracked docs/*.md appears in the `## Documentation` section of docs/INDEX.md.
    doc_index = repo / "docs" / "INDEX.md"
    if doc_index.exists():
        index_text = doc_index.read_text(encoding="utf-8")
        section = re.search(r"^## Documentation\n(.*?)(?=^## |\Z)", index_text, re.MULTILINE | re.DOTALL)
        if section is None:
            failures.append("docs/INDEX.md: missing '## Documentation' section with the documentation map")
        else:
            mapped = set()
            for match in _LINK_RE.finditer(section.group(1)):
                target = unquote(match.group(1).split("#", 1)[0])
                if target and not target.startswith("//") and not _SCHEME_RE.match(target):
                    dest = (doc_index.parent / target).resolve(strict=False)
                    if dest.is_relative_to(repo):
                        mapped.add(dest.relative_to(repo).as_posix())
            failures += [
                f"docs/INDEX.md: docs file missing from documentation map: {rel}"
                for rel in md_files
                if rel.startswith("docs/") and rel not in mapped
            ]
    return failures


def check_markdown(*, repo: Path = REPO_ROOT, **_options) -> CheckResult:
    """Validate internal Markdown links and `docs/INDEX.md` map completeness."""
    try:
        failures = markdown_failures(repo, _tracked(repo, "*.md"), _tracked(repo, "Beam/*.lean", "Beam/**/*.lean"))
    except (OSError, subprocess.CalledProcessError) as error:
        return CheckResult("markdown", False, f"could not list tracked files: {error}")
    return CheckResult("markdown", not failures, "\n".join(failures))


def lean_code(text: str) -> str:
    """`text` with Lean comments and string literals blanked out, keeping every offset and newline."""
    out = list(text)

    def blank(start: int, end: int) -> None:
        for index in range(start, min(end, len(text))):
            if out[index] != "\n":
                out[index] = " "

    index = 0
    while index < len(text):
        if text.startswith("/-", index):
            start, depth, index = index, 1, index + 2
            while index < len(text) and depth:
                if text.startswith("/-", index):
                    depth, index = depth + 1, index + 2
                elif text.startswith("-/", index):
                    depth, index = depth - 1, index + 2
                else:
                    index += 1
            blank(start, index)
        elif text.startswith("--", index):
            end = text.find("\n", index)
            end = len(text) if end < 0 else end
            blank(index, end)
            index = end
        elif text[index] == '"':
            start, index = index, index + 1
            while index < len(text) and text[index] != '"':
                index += 2 if text[index] == "\\" else 1
            index += 1
            blank(start, index)
        else:
            index += 1
    return "".join(out)


def _lean_sources(paths: Sequence[Path]):
    """Each Lean file under `paths` with its code: comments and string literals blanked."""
    for root in paths:
        for path in sorted(root.rglob("*.lean")) if root.is_dir() else [root]:
            yield path, lean_code(path.read_text(encoding="utf-8"))


_DAEMON_FORBIDDEN = (
    (
        "must not call process-wide exit APIs",
        re.compile(r"\b(IO\.Process\.exit|IO\.exit|Process\.exit|exitIfErrorCode)\b"),
    ),
    ("must not use Lake noBuild configs directly", re.compile(r"noBuild\s*:=\s*true|runBuild.*noBuild")),
    ("must not enable Lake toolchain updates", re.compile(r"updateToolchain\s*:=\s*true")),
)


def check_daemon_safety(*, repo: Path = REPO_ROOT, **_options) -> CheckResult:
    """Importable broker code never exits the process, skips builds, or updates toolchains."""
    broker = repo / "Beam" / "Broker"
    if not broker.is_dir():
        return CheckResult("daemon-safety", False, f"{broker.relative_to(repo).as_posix()}: missing broker sources")
    failures = []
    for path, text in _lean_sources([broker]):
        for line_no, line in enumerate(text.splitlines(), start=1):
            failures += [
                f"{path.relative_to(repo).as_posix()}:{line_no}: daemon/importable broker code {rule}: {line.strip()}"
                for rule, pattern in _DAEMON_FORBIDDEN
                if pattern.search(line)
            ]
        for match in re.finditer(r"LoadConfig\s*:=\s*\{", text):
            depth, index = 1, match.end()
            while index < len(text) and depth:
                depth += {"{": 1, "}": -1}.get(text[index], 0)
                index += 1
            line_no = text.count("\n", 0, match.start()) + 1
            if depth:
                failures.append(f"{path.relative_to(repo).as_posix()}:{line_no}: unterminated LoadConfig literal")
            elif not re.search(r"\bupdateToolchain\s*:=\s*false\b", text[match.end() : index - 1]):
                failures.append(
                    f"{path.relative_to(repo).as_posix()}:{line_no}: "
                    "broker LoadConfig must set updateToolchain := false"
                )
    return CheckResult("daemon-safety", not failures, "\n".join(failures))


_DIRECT_AS_TASK = re.compile(r"\b(?:IO|BaseIO|EIO)\.asTask\b")
_DEDICATED = re.compile(r"(?:Task\.Priority\.dedicated|prio\s*:=\s*\.dedicated)")


def check_task_priority(*, repo: Path = REPO_ROOT, **_options) -> CheckResult:
    """Direct `asTask` calls choose dedicated priority, so blocking tasks never hold Lean's worker pool."""
    failures = []
    for path, text in _lean_sources([repo / "Beam", repo / "tests/lean/BeamTest"]):
        lines = text.splitlines()
        for line_no, line in enumerate(lines, start=1):
            for match in _DIRECT_AS_TASK.finditer(line):
                # `ServerTask.BaseIO.asTask` and friends are already dedicated wrappers.
                if match.start() > 0 and line[match.start() - 1] == ".":
                    continue
                # The call's arguments run on to the following, more deeply indented lines.
                indent = len(line) - len(line.lstrip())
                call = [line[match.end() :]]
                for following in lines[line_no:]:
                    if following.strip() and len(following) - len(following.lstrip()) <= indent:
                        break
                    call.append(following)
                if not _DEDICATED.search("\n".join(call)):
                    failures.append(f"{path.relative_to(repo).as_posix()}:{line_no}: {line.strip()}")
    if failures:
        failures.append(
            "direct IO/BaseIO/EIO.asTask calls must choose dedicated priority explicitly; "
            "blocking or long-lived tasks must not consume Lean's bounded worker pool."
        )
    return CheckResult("task-priority", not failures, "\n".join(failures))


_PRIVATE_BYPASS = re.compile(r"\bmkPrivateNameCore\b")
_RAW_SCRATCH = re.compile(r"\bIO\.FS\.(?:withTempDir|createTempDir)\b")
_LAKE_TARGET = re.compile(r"^lean_(exe|lib)\s+(\S+)\s+where\n((?:[ \t]+\S.*(?:\n|$))*)", re.MULTILINE)
_IMPORT = re.compile(r"^(?:public\s+|private\s+)?(?:meta\s+)?import\s+(?:all\s+)?(\S+)", re.MULTILINE)
_REGISTERS_CASES = re.compile(r"@\[beam_cases?\s")
_FAST_RUNNER = "BeamTest.FastTest"


def _lean_test_roots(repo: Path) -> tuple[set[str], set[str]]:
    """Test executables and explicit `tests/lean` library roots, and the default library roots."""
    runners, aggregates = set(), set()
    for kind, name, body in _LAKE_TARGET.findall((repo / "lakefile.lean").read_text(encoding="utf-8")):
        if 'srcDir := "tests/lean"' not in body:
            continue
        if kind == "exe":
            runners.update(re.findall(r"root\s*:=\s*`(\S+)", body))
        elif globs := re.findall(r"\.one\s+`(\S+?)\]?(?:,|\s|$)", body):
            runners.update(globs)
        else:
            aggregates.update(re.findall(r"roots\s*:=\s*#\[`(\S+?)\]", body) or [name.strip('"«»')])
    return runners, aggregates


def check_lean_tests(*, repo: Path = REPO_ROOT, **_options) -> CheckResult:
    """Lean tests reach no private declarations, allocate scratch only through `withScratchDir`, and run.

    A module that registers cases runs when the fast runner imports it directly. Any other module
    runs when a test executable imports it, or, as a document or project fixture, when a running
    module or a Python test names its path or module name.
    """
    tests = repo / "tests" / "lean"
    paths = sorted(tests.rglob("*.lean"))
    texts = {path: path.read_text(encoding="utf-8") for path in paths}
    # The one owner of raw scratch allocation.
    scratch_owner = tests / "BeamTest" / "Fixture.lean"
    failures = []
    for path, text in texts.items():
        for line_no, line in enumerate(text.splitlines(), start=1):
            where = f"{path.relative_to(repo).as_posix()}:{line_no}"
            if _PRIVATE_BYPASS.search(line):
                failures.append(f"{where}: `mkPrivateNameCore` reaches a private declaration; expose an `Internal` one")
            if path != scratch_owner and (match := _RAW_SCRATCH.search(line)):
                failures.append(f"{where}: raw `{match.group(0)}`; allocate scratch through `withScratchDir`")
    modules = {path.relative_to(tests).with_suffix("").as_posix().replace("/", "."): path for path in paths}
    fast = modules.get(_FAST_RUNNER)
    fast_imports = set(_IMPORT.findall(lean_code(texts[fast]))) if fast else set()
    case_modules = {name for name, path in modules.items() if _REGISTERS_CASES.search(lean_code(texts[path]))}
    failures += [
        f"{modules[name].relative_to(repo).as_posix()}: registers cases, but `{_FAST_RUNNER}` does not import it"
        for name in sorted(case_modules - fast_imports)
    ]

    def names(module: str, text: str) -> bool:
        spellings = (modules[module].relative_to(repo).as_posix(), module)
        return any(re.search(rf"(?<![\w./]){re.escape(spelling)}(?![\w./])", text) for spelling in spellings)

    runners, aggregates = _lean_test_roots(repo)
    namers = [path.read_text(encoding="utf-8") for path in sorted((repo / "tests").rglob("*.py"))]
    reached, pending = set(), [root for root in runners if root in modules]
    while pending:
        while pending:
            if (module := pending.pop()) not in reached:
                reached.add(module)
                namers.append(texts[modules[module]])
                pending += [name for name in _IMPORT.findall(texts[modules[module]]) if name in modules]
        pending = [name for name in modules.keys() - reached - aggregates if any(names(name, text) for text in namers)]
    failures += [
        f"{modules[name].relative_to(repo).as_posix()}: no test executable imports `{name}` and no test names it"
        for name in sorted(modules.keys() - reached - aggregates - case_modules)
    ]
    return CheckResult("lean-tests", not failures, "\n".join(failures))


# Phase 3 deletes these Bash/CMake-only modules (review/TODO.md); until then they keep their
# file-relative roots, shell stubs and direct skips. An entry must name an existing module.
FENCED_PY_TESTS = frozenset(
    {
        "test_ci_steps.py",
        "test_fixture_workspace.py",
        "test_installation_construction.py",
        "test_installation_manifest.py",
        "test_launcher_scripts.py",
        "test_toolchain_compat_owner.py",
        "test_toolchain_registry.py",
        "test_wait_helpers.py",
    }
)
_SHELL_SHEBANG = re.compile(r"#!\s*/(?:usr/)?bin/(?:env\s+)?(?:ba|da|z)?sh\b")
# Skips and expected failures that leave no host-skip receipt. `conftest.py` owns `skip_on_host`.
_SILENT_SKIPS = frozenset({"skip", "xfail", "importorskip"})
_SKIP_OWNER = "conftest.py"


def _this_file(node: ast.expr) -> bool:
    """`Path(__file__)`, optionally through `.resolve()` or `.absolute()`."""
    while (
        isinstance(node, ast.Call)
        and isinstance(node.func, ast.Attribute)
        and node.func.attr in {"resolve", "absolute"}
        and not node.args
    ):
        node = node.func.value
    return (
        isinstance(node, ast.Call)
        and getattr(node.func, "id", getattr(node.func, "attr", None)) == "Path"
        and [getattr(arg, "id", None) for arg in node.args] == ["__file__"]
    )


def _silent_skip(node: ast.AST) -> str | None:
    """The form of a direct pytest skip or expected failure: a call, a marker, or an import."""
    if isinstance(node, ast.ImportFrom) and node.module == "pytest":
        names = sorted(alias.name for alias in node.names if alias.name in _SILENT_SKIPS)
        return f"`from pytest import {', '.join(names)}`" if names else None
    if not isinstance(node, ast.Attribute) or node.attr not in _SILENT_SKIPS:
        return None
    owner = node.value
    if isinstance(owner, ast.Name) and owner.id == "pytest":
        return f"`pytest.{node.attr}`"
    if (
        node.attr != "importorskip"
        and isinstance(owner, ast.Attribute)
        and owner.attr == "mark"
        and isinstance(owner.value, ast.Name)
        and owner.value.id == "pytest"
    ):
        return f"`pytest.mark.{node.attr}`"
    return None


def python_test_violations(path: Path, repo: Path) -> list[str]:
    """File-relative checkout roots, shell-script stubs, and silent skips in one `tests/py` module."""
    failures = []
    try:
        tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    except SyntaxError as error:
        return [f"{path.relative_to(repo).as_posix()}:{error.lineno}: does not parse: {error.msg}"]
    for node in sorted(ast.walk(tree), key=lambda node: getattr(node, "lineno", 0)):
        where = f"{path.relative_to(repo).as_posix()}:{getattr(node, 'lineno', 0)}"
        if isinstance(node, ast.Attribute) and (
            (node.attr == "parents" and _this_file(node.value))
            or (
                node.attr == "parent"
                and isinstance(node.value, ast.Attribute)
                and node.value.attr == "parent"
                and _this_file(node.value.value)
            )
        ):
            failures.append(f"{where}: derives the checkout from `__file__`; use the shared `REPO_ROOT`")
        elif (
            isinstance(node, ast.Constant) and isinstance(node.value, str) and _SHELL_SHEBANG.match(node.value.lstrip())
        ):
            failures.append(f"{where}: shell-script stub; write stubs with the cross-platform `write_stub_command`")
        elif path.name != _SKIP_OWNER and (form := _silent_skip(node)):
            failures.append(f"{where}: {form} leaves no receipt; use `skip_on_host` or `skipif`")
    return failures


def check_python_tests(*, repo: Path = REPO_ROOT, **_options) -> CheckResult:
    """`tests/py` derives no checkout root from `__file__`, writes no shell-script stubs, and skips only
    through `skip_on_host` or `skipif`."""
    tests = repo / "tests" / "py"
    failures = [
        f"FENCED_PY_TESTS: {name} no longer exists; remove it from the allowlist"
        for name in sorted(FENCED_PY_TESTS)
        if not (tests / name).is_file()
    ]
    for path in sorted(tests.rglob("*.py")):
        if path.name not in FENCED_PY_TESTS:
            failures += python_test_violations(path, repo)
    return CheckResult("python-tests", not failures, "\n".join(failures))


# One table for `uv run lint` and the `beam-test` lint steps; every check takes `repo` and `check_only`.
CHECKS = {
    "python": check_python,
    "shell": check_shell,
    "markdown": check_markdown,
    "daemon-safety": check_daemon_safety,
    "task-priority": check_task_priority,
    "lean-tests": check_lean_tests,
    "python-tests": check_python_tests,
}
TARGETS = tuple(CHECKS)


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
    targets: Sequence[str] = TARGETS, *, check_only: bool = False, repo: Path = REPO_ROOT
) -> list[CheckResult]:
    return [CHECKS[name](repo=repo, check_only=check_only) for name in targets or TARGETS]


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
