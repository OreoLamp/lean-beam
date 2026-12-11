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
import re
import subprocess
import sys
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import unquote

from beam_test import REPO_ROOT, processes
from beam_test.sdk import exe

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


def _run(command: Sequence[str], *, cwd: Path, timeout: float = 300) -> subprocess.CompletedProcess[str] | str:
    try:
        return processes.run(command, cwd=cwd, timeout=timeout)
    except FileNotFoundError:
        return f"missing required tool {command[0]!r} on PATH"
    except subprocess.TimeoutExpired:
        return f"{command[0]!r} did not finish within {timeout:g}s"


def _dev_tool(name: str) -> str:
    """Prefer the tool installed beside this interpreter (a locked dev dependency) over `PATH`."""
    sibling = Path(sys.executable).parent / exe(name)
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


def _tracked(repo: Path, *patterns: str, untracked: bool = False) -> list[str]:
    """Files Git tracks, and with `untracked` also unignored new files, matching `patterns`."""
    extra = ["--others", "--exclude-standard"] if untracked else []
    result = processes.run(["git", "ls-files", "--cached", *extra, *patterns], cwd=repo, timeout=60)
    if result.returncode:
        raise OSError(f"git ls-files exited {result.returncode}: {result.stderr.strip()}")
    return result.stdout.splitlines()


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
    except OSError as error:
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
_RAW_PROCESS = re.compile(r"\bIO\.Process\.(?:spawn|output|run)\b")
# Owners of Lean test process starts, which check the running case's level and needs.
_PROCESS_OWNERS = frozenset({"BeamTest/Fixture.lean", "BeamTest/Broker/ProcessUtil.lean"})
# Removal-only: modules that still start processes directly. T1-2 replaces their host-tool
# shell-outs and Python children with native helpers and the `Peer` executable, emptying this set.
_PROCESS_PENDING = frozenset(
    {
        "BeamTest/Broker/BackendStartupTest.lean",
        "BeamTest/Broker/CliDaemonTest.lean",
        "BeamTest/Broker/DocumentAdmissionTest.lean",
        "BeamTest/Broker/FeedbackTest.lean",
        "BeamTest/Broker/FixtureChild.lean",
        "BeamTest/Broker/InterruptWatcherTest.lean",
        "BeamTest/Broker/OutputTest.lean",
        "BeamTest/Broker/ProcessScopeTest.lean",
        "BeamTest/Broker/PublicationTest.lean",
        "BeamTest/Broker/SaveAdmissionTest.lean",
        "BeamTest/Broker/SaveImportTest.lean",
        "BeamTest/Broker/StreamContractTest.lean",
        "BeamTest/Broker/StreamDedupTest.lean",
        "BeamTest/Broker/TeardownTest.lean",
        "BeamTest/Broker/WorkerFixture.lean",
        "BeamTest/Broker/WorkspaceOutputTest.lean",
        "BeamTest/Cli/ClientDoctorTest.lean",
        "BeamTest/Installation/LookupTest.lean",
        "BeamTest/SystemContractTest.lean",
    }
)
_LAKE_TARGET = re.compile(r"^lean_(exe|lib)\s+(\S+)\s+where\n((?:[ \t]+\S.*(?:\n|$))*)", re.MULTILINE)
_IMPORT = re.compile(r"^(?:public\s+|private\s+)?(?:meta\s+)?import\s+(?:all\s+)?(\S+)", re.MULTILINE)
_REGISTERS_CASES = re.compile(r"@\[beam_case(?:s|_source)?\s")
CASES_MODULE = "BeamTest.Cases"
_CASES_HEADER = """/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

-- Generated by `uv run lint` from the modules that register cases. Do not edit.
"""


def cases_aggregator(modules: Sequence[str]) -> str:
    """The text of `BeamTest/Cases.lean`, importing each case-registering module."""
    return _CASES_HEADER + "".join(f"import {module}\n" for module in sorted(modules))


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


def check_lean_tests(*, repo: Path = REPO_ROOT, check_only: bool = False, **_options) -> CheckResult:
    """Lean tests reach no private declarations, allocate scratch only through `withScratchDir`, start
    processes only through the owners that check levels, and run.

    A module that registers cases runs through the generated `BeamTest.Cases`, which this check
    writes (or, with `check_only`, requires to be current). Any other module
    runs when a test executable imports it, or, as a document or project fixture, when a running
    module or a Python test names its path or module name.
    """
    tests = repo / "tests" / "lean"
    paths = sorted(tests.rglob("*.lean"))
    texts = {path: path.read_text(encoding="utf-8") for path in paths}
    # The one owner of raw scratch allocation.
    scratch_owner = tests / "BeamTest" / "Fixture.lean"
    failures = [
        f"_PROCESS_PENDING: {name} no longer starts processes directly; remove it"
        for name in sorted(_PROCESS_PENDING)
        if not (tests / name).is_file()
        or not _RAW_PROCESS.search(lean_code((tests / name).read_text(encoding="utf-8")))
    ]
    for path, text in texts.items():
        relative = path.relative_to(tests).as_posix()
        if relative not in _PROCESS_OWNERS | _PROCESS_PENDING:
            for match in _RAW_PROCESS.finditer(lean_code(text)):
                line_no = text.count("\n", 0, match.start()) + 1
                failures.append(
                    f"{path.relative_to(repo).as_posix()}:{line_no}: raw `{match.group(0)}`; start processes through "
                    "`BeamTest.Fixture` or `ProcessUtil`, which check the case's level and needs"
                )
        for line_no, line in enumerate(text.splitlines(), start=1):
            where = f"{path.relative_to(repo).as_posix()}:{line_no}"
            if _PRIVATE_BYPASS.search(line):
                failures.append(f"{where}: `mkPrivateNameCore` reaches a private declaration; expose an `Internal` one")
            if path != scratch_owner and (match := _RAW_SCRATCH.search(line)):
                failures.append(f"{where}: raw `{match.group(0)}`; allocate scratch through `withScratchDir`")
    modules = {path.relative_to(tests).with_suffix("").as_posix().replace("/", "."): path for path in paths}
    case_modules = {name for name, path in modules.items() if _REGISTERS_CASES.search(lean_code(texts[path]))}
    aggregator = tests / (CASES_MODULE.replace(".", "/") + ".lean")
    expected = cases_aggregator(case_modules)
    current = texts.get(aggregator)
    if current != expected:
        if check_only:
            failures.append(f"{aggregator.relative_to(repo).as_posix()}: stale; run `uv run lint` to regenerate it")
        else:
            aggregator.write_text(expected, encoding="utf-8", newline="\n")
            modules[CASES_MODULE], texts[aggregator] = aggregator, expected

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


_SHELL_SHEBANG = re.compile(r"#!\s*/(?:usr/)?bin/(?:env\s+)?(?:ba|da|z)?sh\b")
# Skips and expected failures: a test declares what it cannot run with `on(...)`, a need fixture or
# `known_bug(...)`, so its record says why. The `cases` plugin fails any other skip at run time.
_SKIPS = frozenset({"skip", "skipif", "xfail", "importorskip"})
# Single owners: only `processes` starts children, only `env` reads the host environment, only `sdk`
# spells executable names. `legacy` re-exports them for retiring callers and is exempt.
_PROCESS_OWNER, _ENV_OWNER, _EXE_OWNER, _LEGACY = "processes.py", "env.py", "sdk.py", "legacy.py"
# `REPO_ROOT` and `write_stub_command` own the forms the rules below forbid everywhere else.
_ROOT_OWNER, _STUB_OWNER = "__init__.py", "scratch.py"
_PROCESS_STARTS = {
    "subprocess": {"run", "Popen", "call", "check_call", "check_output", "getoutput", "getstatusoutput"},
    "os": {"system", "popen", "startfile"},
    "asyncio": {"create_subprocess_exec", "create_subprocess_shell"},
}
_OS_PROCESS_PREFIXES = ("spawn", "exec", "posix_spawn", "fork")
_ENV_READS = {"environ", "environb", "getenv", "getenvb", "putenv", "unsetenv"}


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


def _skip(node: ast.AST) -> str | None:
    """The form of a pytest skip or expected failure: a call, a marker, or an import."""
    if isinstance(node, ast.ImportFrom) and node.module == "pytest":
        names = sorted(alias.name for alias in node.names if alias.name in _SKIPS)
        return f"`from pytest import {', '.join(names)}`" if names else None
    if not isinstance(node, ast.Attribute) or node.attr not in _SKIPS:
        return None
    owner = node.value
    if isinstance(owner, ast.Name) and owner.id == "pytest":
        return f"`pytest.{node.attr}`"
    if isinstance(owner, ast.Attribute) and owner.attr == "mark" and getattr(owner.value, "id", None) == "pytest":
        return f"`pytest.mark.{node.attr}`"
    return None


def _process_start(node: ast.AST) -> str | None:
    if isinstance(node, ast.ImportFrom) and node.module in _PROCESS_STARTS:
        names = sorted(alias.name for alias in node.names if alias.name in _PROCESS_STARTS[node.module])
        return f"`from {node.module} import {', '.join(names)}`" if names else None
    # Any reference, not only a call: a subclass, a stored callable or a wrapper starts processes too.
    if isinstance(node, ast.Attribute):
        module, name = getattr(node.value, "id", None), node.attr
        if name in _PROCESS_STARTS.get(module, ()) or (module == "os" and name.startswith(_OS_PROCESS_PREFIXES)):
            return f"`{module}.{name}`"
    return None


def _env_read(node: ast.AST) -> str | None:
    if isinstance(node, ast.ImportFrom) and node.module == "os":
        names = sorted(alias.name for alias in node.names if alias.name in _ENV_READS)
        return f"`from os import {', '.join(names)}`" if names else None
    if isinstance(node, ast.Attribute) and node.attr in _ENV_READS and getattr(node.value, "id", None) == "os":
        return f"`os.{node.attr}`"
    return None


def _imports_legacy(node: ast.AST) -> bool:
    if isinstance(node, ast.ImportFrom):
        return node.module in ("beam_test.legacy", "legacy") or (
            node.module in ("beam_test", None) and any(alias.name == "legacy" for alias in node.names)
        )
    return isinstance(node, ast.Import) and any(alias.name == "beam_test.legacy" for alias in node.names)


def python_test_violations(path: Path, repo: Path) -> list[str]:
    """Structural rules for one harness or `tests/py` module; see `check_python_tests`."""
    failures = []
    try:
        tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    except SyntaxError as error:
        return [f"{path.relative_to(repo).as_posix()}:{error.lineno}: does not parse: {error.msg}"]
    is_test = path.parent.name == "py"
    for node in sorted(ast.walk(tree), key=lambda node: getattr(node, "lineno", 0)):
        where = f"{path.relative_to(repo).as_posix()}:{getattr(node, 'lineno', 0)}"
        if (
            path.name != _ROOT_OWNER
            and isinstance(node, ast.Attribute)
            and (
                (node.attr == "parents" and _this_file(node.value))
                or (
                    node.attr == "parent"
                    and isinstance(node.value, ast.Attribute)
                    and node.value.attr == "parent"
                    and _this_file(node.value.value)
                )
            )
        ):
            failures.append(f"{where}: derives the checkout from `__file__`; use the shared `REPO_ROOT`")
        elif (
            path.name != _STUB_OWNER
            and isinstance(node, ast.Constant)
            and isinstance(node.value, str)
            and _SHELL_SHEBANG.match(node.value.lstrip())
        ):
            failures.append(f"{where}: shell-script stub; write stubs with the cross-platform `write_stub_command`")
        elif is_test and (form := _skip(node)):
            failures.append(f"{where}: {form}; declare `on(...)`, a need fixture or `known_bug(...)` instead")
        # The owner's own tests patch the `subprocess` calls it makes.
        elif path.name not in (_PROCESS_OWNER, "test_processes.py") and (form := _process_start(node)):
            failures.append(
                f"{where}: {form} starts a process; use `processes.run`/`Owned` (tests: the `spawn` fixture)"
            )
        elif path.name != _ENV_OWNER and (form := _env_read(node)):
            failures.append(f"{where}: {form}; only `env` reads the host environment (tests: `monkeypatch.setenv`)")
        elif path.name not in (_EXE_OWNER, "lint.py") and isinstance(node, ast.Constant) and node.value == ".exe":
            failures.append(f"{where}: spells the `.exe` suffix; use `sdk.exe(name)`")
        elif _imports_legacy(node):
            failures.append(f"{where}: imports `beam_test.legacy`, which only retiring callers may use")
    return failures


def check_python_tests(*, repo: Path = REPO_ROOT, **_options) -> CheckResult:
    """`tests/beam_test` and `tests/py`: single owners for process starts, the host environment and
    executable names; no `legacy` imports; no checkout root from `__file__`; no shell-script stubs;
    and in tests, no skips other than declared platforms, needs and known bugs."""
    paths = [*sorted((repo / "tests/beam_test").glob("*.py")), *sorted((repo / "tests/py").rglob("*.py"))]
    failures = [
        failure
        for path in paths
        if path.name != _LEGACY or path.parent.name != "beam_test"
        for failure in python_test_violations(path, repo)
    ]
    return CheckResult("python-tests", not failures, "\n".join(failures))


# Code may not depend on the gitignored `review/` notes, which other checkouts do not have.
_REVIEW_REF = re.compile(r"(?<![\w./-])review/")
_CODE_GLOBS = ("*.py", "*.lean", "*.sh", "*.toml", "*.yml", "*.yaml", "*.json", "scripts/*")
_REVIEW_REF_OWNERS = {"tests/beam_test/lint.py", "tests/py/test_lint.py"}


def check_review_refs(*, repo: Path = REPO_ROOT, **_options) -> CheckResult:
    """Code that is or can be committed names nothing under the private, gitignored `review/` directory."""
    try:
        # This check and its test name the directory it guards.
        files = sorted(set(_tracked(repo, *_CODE_GLOBS, untracked=True)) - _REVIEW_REF_OWNERS)
    except OSError as error:
        return CheckResult("review-refs", False, f"could not list tracked files: {error}")
    failures = []
    for name in files:
        path = repo / name
        if not path.is_file():
            continue
        for number, line in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
            if _REVIEW_REF.search(line):
                failures.append(f"{name}:{number}: refers to the private `review/` notes")
    return CheckResult("review-refs", not failures, "\n".join(failures))


# Import-graph rules for shipped Beam modules: (roots, forbidden prefixes, why).
_BOUNDARIES = (
    (
        (
            "Beam.Version",
            "Beam.Runtime",
            "Beam.BuildInfo",
            "Beam.Broker.Config",
            "Beam.Cli.DaemonConfig",
            "Beam.Cli.DaemonManager",
            "Beam.Mcp.Projection",
            "Beam.Mcp.Protocol",
            "Beam.Mcp.Reporting",
            "Beam.Mcp.Server",
            "Beam.Mcp.StdioServer",
        ),
        ("Beam.Install", "Beam.Installation", "Beam.Cli.Installation", "Beam.Mcp.Application"),
        "shared execution modules import no installation code",
    ),
    (
        (
            "Beam.Installation.Lookup",
            "Beam.Installation.Manifest",
            "Beam.Installation.StandaloneLayout",
            "Beam.Installation.Bundled",
            "Beam.Mcp.Application",
            "Beam.Broker.ServerMain",
        ),
        ("Beam.Cli",),
        "shared installation modules import no CLI code",
    ),
    (
        ("Beam.Mcp.Reporting",),
        ("Beam.Broker.Server", "Beam.Mcp.Server", "Beam.Mcp.StdioServer", "Beam.Cli.DaemonManager"),
        "reporting imports no runtime server",
    ),
    (
        ("Beam.Cli", "Beam.Broker.ServerMain", "Beam.Mcp.ServerMain", "Beam.LSP"),
        ("Beam.Install",),
        "shipped roots import no source installer",
    ),
)
_BOUNDARY_IMPORT = re.compile(r"^(?:public[ \t]+)?import[ \t]+([^\n]+)", re.MULTILINE)


def boundary_violations(repo: Path, roots: Sequence[str], forbidden: Sequence[str]) -> list[str]:
    """Import chains from `roots` that reach a module under one of `forbidden`."""
    failures = []
    for root in roots:
        if not (repo / (root.replace(".", "/") + ".lean")).is_file():
            failures.append(f"missing boundary root: {root}")
            continue
        pending, visited = [(root, [root])], set()
        while pending:
            module, chain = pending.pop()
            if module in visited:
                continue
            visited.add(module)
            if any(module == name or module.startswith(name + ".") for name in forbidden):
                failures.append(" -> ".join(chain))
                continue
            source = repo / (module.replace(".", "/") + ".lean")
            if module.startswith("Beam.") and not source.is_file():
                failures.append("missing local module: " + " -> ".join(chain))
            elif source.is_file():
                for line in _BOUNDARY_IMPORT.findall(lean_code(source.read_text(encoding="utf-8"))):
                    pending.extend((name, [*chain, name]) for name in line.split())
    return failures


def check_runtime_boundary(*, repo: Path = REPO_ROOT, **_options) -> CheckResult:
    """Shipped Beam modules keep their import boundaries (installation, CLI, servers, installer)."""
    failures = [
        f"{why}: {violation}"
        for roots, forbidden, why in _BOUNDARIES
        for violation in boundary_violations(repo, roots, forbidden)
    ]
    return CheckResult("runtime-boundary", not failures, "\n".join(failures))


# One table for `uv run lint` and the `beam-test` lint steps; every check takes `repo` and `check_only`.
CHECKS = {
    "python": check_python,
    "shell": check_shell,
    "markdown": check_markdown,
    "daemon-safety": check_daemon_safety,
    "task-priority": check_task_priority,
    "lean-tests": check_lean_tests,
    "python-tests": check_python_tests,
    "review-refs": check_review_refs,
    "runtime-boundary": check_runtime_boundary,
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
