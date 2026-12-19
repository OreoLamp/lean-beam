# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Unit tests for the unified `uv run lint` runner (`tests/beam_test/lint.py`)."""

from __future__ import annotations

import json
from pathlib import Path

import pytest
from beam_test import lint
from beam_test.scratch import write_stub_command


def _make_fake_ruff(tmp_path: Path, body: str) -> tuple[str, Path]:
    log = tmp_path / "ruff-calls.jsonl"
    script = write_stub_command(
        tmp_path,
        "fake-ruff",
        "import json, pathlib, sys\n"
        f"log = pathlib.Path({str(log)!r})\n"
        "with log.open('a', encoding='utf-8') as handle:\n"
        "    handle.write(json.dumps(sys.argv[1:]) + '\\n')\n"
        f"{body}\n",
    )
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


def test_default_mode_fixes_silently_then_reports_remaining_errors(tmp_path, spawn):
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


def test_default_mode_surfaces_ruff_crash_on_fix_pass(tmp_path, spawn):
    ruff, log = _make_fake_ruff(
        tmp_path, "print('ruff failed: invalid pyproject.toml', file=sys.stderr)\nsys.exit(2)\n"
    )
    result = lint.check_python(repo=tmp_path, check_only=False, ruff=ruff)
    assert not result.ok
    assert "invalid pyproject.toml" in result.output
    assert _read_calls(log) == [["check", "--fix", "--quiet", "tests", "scripts"]]


def test_check_mode_never_mutates_and_checks_format(tmp_path, spawn):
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


def _write(root: Path, files: dict[str, str]) -> Path:
    for relative, text in files.items():
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
    return root


def test_daemon_safety_rejects_exits_and_lake_configs_outside_their_owner(tmp_path):
    # `LakeEnv.lean` owns the one LoadConfig constructor; a theorem there pins its toolchain policy.
    clean = "def brokerLoadConfig : LoadConfig := { updateToolchain := false }\n"
    assert lint.check_daemon_safety(repo=_write(tmp_path / "clean", {"Beam/Broker/LakeEnv.lean": clean})).ok
    repo = _write(
        tmp_path / "faulty",
        {
            "Beam/Broker/A.lean": "def stop : IO Unit := IO.Process.exit 1\n",
            "Beam/Broker/B.lean": "def cfg : LoadConfig := { updateToolchain := false }\n",
            "Beam/Broker/C.lean": "def cfg := { updateToolchain := true }\n",
            # A comment or string can neither satisfy nor trip a rule.
            "Beam/Broker/D.lean": '/- IO.Process.exit 1, LoadConfig -/ def doc := "updateToolchain := true"\n',
            # A quote character opens no string, so the code after it stays visible.
            "Beam/Broker/E.lean": "def x' := ['\"', '\\'', x' ]\ndef stop := IO.Process.exit 1\n",
        },
    )
    result = lint.check_daemon_safety(repo=repo)
    assert not result.ok
    assert result.output.splitlines() == [
        "Beam/Broker/A.lean:1: daemon/importable broker code must not call process-wide exit APIs: "
        "def stop : IO Unit := IO.Process.exit 1",
        "Beam/Broker/B.lean:1: build Lake's LoadConfig only through `brokerLoadConfig`, which never updates the"
        " toolchain",
        "Beam/Broker/C.lean:1: daemon/importable broker code must not enable Lake toolchain updates: "
        "def cfg := { updateToolchain := true }",
        "Beam/Broker/E.lean:2: daemon/importable broker code must not call process-wide exit APIs: "
        "def stop := IO.Process.exit 1",
    ]


def test_daemon_safety_rejects_a_lake_helper_deadline(tmp_path):
    # The rule owns "no fixed deadline" for the helper's wait; a comment or string cannot trip it.
    clean = '/- no deadline -/ def wait := IO.wait task -- timeout\ndef note := "deadline"\n'
    assert lint.check_daemon_safety(repo=_write(tmp_path / "clean", {"Beam/Broker/LakeHelper.lean": clean})).ok
    faulty = "def wait (deadline : Nat) := do\n  let now ← IO.monoMsNow\n  pure ()\n"
    result = lint.check_daemon_safety(repo=_write(tmp_path / "faulty", {"Beam/Broker/LakeHelper.lean": faulty}))
    assert [line.split(": ", 1)[0] for line in result.output.splitlines()] == [
        "Beam/Broker/LakeHelper.lean:1",
        "Beam/Broker/LakeHelper.lean:2",
    ], result.output
    assert not result.ok


def test_daemon_safety_fails_without_broker_sources(tmp_path):
    result = lint.check_daemon_safety(repo=_write(tmp_path, {"Beam/Other.lean": ""}))
    assert (result.ok, result.output) == (False, "Beam/Broker: missing broker sources")


def test_task_priority_allows_tasks_only_through_the_dedicated_owner(tmp_path):
    message = "start tasks through `Beam.dedicatedTask`, which never takes a slot in Lean's bounded worker pool"
    repo = _write(
        tmp_path,
        {
            "Beam/Task.lean": "def dedicatedTask := IO.asTask act (prio := .dedicated)\n",
            "Beam/A.lean": (
                "def a := IO.asTask (prio := .dedicated) act\n"
                "def b := ServerTask.BaseIO.asTask act\n"
                "def c := Beam.dedicatedTask act -- IO.asTask\n"
            ),
            "tests/lean/BeamTest/T.lean": "def d := EIO.asTask act Task.Priority.dedicated\n",
        },
    )
    result = lint.check_task_priority(repo=repo)
    assert not result.ok
    assert result.output.splitlines() == [f"Beam/A.lean:1: {message}", f"tests/lean/BeamTest/T.lean:1: {message}"]


def test_markdown_reports_targets_anchors_payload_escapes_and_map_gaps(tmp_path):
    repo = _write(
        tmp_path,
        {
            "docs/INDEX.md": "# Index\n\n## Documentation\n\n- [Index](INDEX.md)\n- [Guide](GUIDE.md)\n",
            "docs/GUIDE.md": "# Guide\n\n## Real Heading\n\n[ok](#real-heading) [bad](#missing) [gone](NOPE.md)\n",
            "docs/UNMAPPED.md": "# Unmapped\n",
            "skills/lean-beam/SKILL.md": "[out](../../docs/GUIDE.md)\n",
        },
    )
    files = ["docs/INDEX.md", "docs/GUIDE.md", "docs/UNMAPPED.md", "skills/lean-beam/SKILL.md"]
    assert lint.markdown_failures(repo, files, []) == [
        "docs/GUIDE.md: missing markdown anchor: #missing",
        "docs/GUIDE.md: missing link target: NOPE.md",
        "skills/lean-beam/SKILL.md: link leaves installed skill payload: ../../docs/GUIDE.md",
        "docs/INDEX.md: docs file missing from documentation map: docs/UNMAPPED.md",
    ]
    # Anchors are read afresh on each call, so an edit between runs is seen.
    (repo / "docs/GUIDE.md").write_text("# Guide\n\n## Missing\n\n[ok](#missing)\n", encoding="utf-8")
    assert lint.markdown_failures(repo, ["docs/INDEX.md", "docs/GUIDE.md"], []) == []


def test_bash32_guard_rejects_raw_array_expansions_only(tmp_path):
    script = _write(tmp_path, {"a.sh": 'echo ${args[@]+"${args[@]}"}\necho "${args[@]}"\n'}) / "a.sh"
    assert lint.bash32_array_violations([script], tmp_path) == ["a.sh:2: ${args[@]}"]


def test_shell_reports_a_missing_shellcheck(tmp_path):
    _write(tmp_path, {"scripts/a.sh": "exit 0\n"})
    result = lint.check_shell(repo=tmp_path, shellcheck=str(tmp_path / "no-such-shellcheck"))
    assert not result.ok and "missing required tool" in result.output


_LAKEFILE = (
    'lean_lib Tests where\n  srcDir := "tests/lean"\n\n'
    'lean_lib Gate where\n  srcDir := "tests/lean"\n  globs := #[.one `Gate]\n\n'
    'lean_exe "runner" where\n  srcDir := "tests/lean"\n  root := `BeamTest.Runner\n\n'
    'lean_exe "beam-test-engine" where\n  srcDir := "tests/lean"\n  root := `BeamTest.Engine\n\n'
    'lean_exe "product" where\n  root := `Beam.Product\n'
)
_LEAN_TESTS = {
    "lakefile.lean": _LAKEFILE,
    # A library without `roots` aggregates its own name, not `BeamTest`.
    "tests/lean/Tests.lean": "import BeamTest.Orphan\n",
    "tests/lean/BeamTest.lean": "",
    "tests/lean/Gate.lean": "def gate := 1\n",
    "tests/lean/BeamTest/Runner.lean": (
        "public import BeamTest.Fixture\nprivate meta import BeamTest.Scratch\nimport BeamTest.Faults\n"
    ),
    "tests/lean/BeamTest/Engine.lean": "import BeamTest.Cases\n",
    "tests/lean/BeamTest/Fixture.lean": (
        "def withScratchDir := IO.FS.createTempDir\ndef start := IO.Process.spawn {}\n"
    ),
    # Only `Fixture.lean` owns raw scratch and process starts, even under the same names.
    "tests/lean/BeamTest/Scratch.lean": "def withScratchDir := IO.FS.createTempDir\n",
    "tests/lean/BeamTest/Faults.lean": (
        "def a := IO.FS.withTempDir fun d => pure d\n"
        "def b := mkIdent (mkPrivateNameCore `Beam.X n)\n"
        'def c := openDoc "tests/lean/BeamTest/Fixtures/Doc.lean"\n'
        "-- Mentioning Stem alone names no module, nor IO.Process.output in a comment.\n"
        'def d := IO.Process.output { cmd := "ln" }\n'
        "def e := try close catch _ => pure ()\n"
        "-- A comment may say catch _ => pure ().\n"
    ),
    "tests/lean/BeamTest/Fixtures/Doc.lean": "import BeamTest.Fixtures.Dep\n",
    "tests/lean/BeamTest/Fixtures/Dep.lean": "def dep := 1\n",
    "tests/lean/BeamTest/Fixtures/Stem.lean": "def stem := 1\n",
    "tests/lean/BeamTest/Fixtures/Oracle.lean": "def oracle := 1\n",
    "tests/py/test_oracle.py": 'ORACLE = "tests/lean/BeamTest/Fixtures/Oracle.lean"\n',
    "tests/lean/BeamTest/Orphan.lean": "def raw := IO.FS.createTempDir\n",
    # Registering modules run through the generated aggregator, whatever imports them.
    "tests/lean/BeamTest/RunCases.lean": '@[beam_case pure "run"] def run : Except String Unit := pure ()\n',
    "tests/lean/BeamTest/Pending.lean": 'def p := IO.Process.run { cmd := "true" }\n',
}


def test_lean_tests_rejects_private_access_raw_scratch_raw_processes_and_unrun_modules(tmp_path, monkeypatch):
    monkeypatch.setattr(lint, "_PROCESS_FROZEN", {"BeamTest/Pending.lean": "T3", "BeamTest/Gone.lean": "T3"})
    repo = _write(tmp_path, _LEAN_TESTS)
    result = lint.check_lean_tests(repo=repo)
    assert not result.ok
    assert result.output.splitlines() == [
        "_PROCESS_FROZEN: BeamTest/Gone.lean no longer starts processes directly; remove it",
        "tests/lean/BeamTest/Faults.lean:5: raw `IO.Process.output`; start processes through"
        " `BeamTest.Fixture.spawn`, whose `Program` checks the case's level and needs",
        "tests/lean/BeamTest/Faults.lean:1: raw `IO.FS.withTempDir`; allocate scratch through `withScratchDir`",
        "tests/lean/BeamTest/Faults.lean:2: `mkPrivateNameCore` reaches a private declaration;"
        " expose an `Internal` one",
        "tests/lean/BeamTest/Faults.lean:6: `catch _ => pure ()` discards every error; report cleanup through"
        " `withFixtureCleanup`, or match the one expected failure",
        "tests/lean/BeamTest/Orphan.lean:1: raw `IO.FS.createTempDir`; allocate scratch through `withScratchDir`",
        "tests/lean/BeamTest/Scratch.lean:1: raw `IO.FS.createTempDir`; allocate scratch through `withScratchDir`",
        "tests/lean/BeamTest.lean: no test executable imports `BeamTest` and no test names it",
        "tests/lean/BeamTest/Fixtures/Stem.lean: no test executable imports `BeamTest.Fixtures.Stem`"
        " and no test names it",
        "tests/lean/BeamTest/Orphan.lean: no test executable imports `BeamTest.Orphan` and no test names it",
        "tests/lean/BeamTest/Pending.lean: no test executable imports `BeamTest.Pending` and no test names it",
    ]
    # The fix mode generated the aggregator of registering modules.
    assert (repo / "tests/lean/BeamTest/Cases.lean").read_text() == lint.cases_aggregator(["BeamTest.RunCases"])


def test_lean_tests_check_mode_reports_a_stale_aggregator_without_writing(tmp_path, monkeypatch):
    monkeypatch.setattr(lint, "_PROCESS_FROZEN", {})
    repo = _write(tmp_path, {**_LEAN_TESTS, "tests/lean/BeamTest/Cases.lean": "stale\n"})
    result = lint.check_lean_tests(repo=repo, check_only=True)
    assert "tests/lean/BeamTest/Cases.lean: stale; run `uv run lint` to regenerate it" in result.output.splitlines()
    assert (repo / "tests/lean/BeamTest/Cases.lean").read_text() == "stale\n"


def test_python_tests_rejects_file_relative_roots_and_shell_stubs(tmp_path):
    faulty = (
        "from pathlib import Path\n"
        "ROOT = Path(__file__).resolve().parents[2]\n"
        "UP = Path(__file__).parent.parent\n"
        'SIBLING = Path(__file__).parent / "fixtures"\n'
        "STUB = '#!/bin/sh\\nexit 0\\n'\n"
        "def stub(x):\n"
        "    return f'#!/usr/bin/env bash\\n{x}'\n"
        'SHELL = ["/bin/sh", "-c", "true"]\n'
        "DOC = 'run #!/bin/sh stubs elsewhere'\n"
        'DEDENTED = """\n    #!/bin/sh\n"""\n'
    )
    repo = _write(tmp_path, {"tests/py/test_a.py": faulty, "tests/fenced/test_fenced.py": faulty})
    result = lint.check_python_tests(repo=repo)
    assert not result.ok
    root = "derives the checkout from `__file__`; use the shared `REPO_ROOT`"
    stub = "shell-script stub; write stubs with the cross-platform `write_stub_command`"
    assert result.output.splitlines() == [
        f"tests/py/test_a.py:2: {root}",
        f"tests/py/test_a.py:3: {root}",
        f"tests/py/test_a.py:5: {stub}",
        f"tests/py/test_a.py:7: {stub}",
        f"tests/py/test_a.py:10: {stub}",
    ]


def test_python_tests_rejects_every_skip_form(tmp_path):
    """*Catches* a skip that bypasses `on`, a need fixture or `known_bug`, in any module, conftest included."""
    skips = (
        "import pytest\n"
        "from pytest import importorskip, skip\n"
        'pytest.skip("module", allow_module_level=True)\n'
        "@pytest.mark.skip\n"
        "def test_a(): pytest.xfail('later')\n"
        "@pytest.mark.xfail(strict=True)\n"
        "def test_b(): pytest.importorskip('tomllib')\n"
        '@pytest.mark.skipif(True, reason="not allowed")\n'
        "def test_c(): pass\n"
        '@pytest.mark.on("posix")\n'
        "def test_d(): pass\n"
    )
    repo = _write(
        tmp_path,
        {
            "tests/py/test_a.py": skips,
            "tests/py/conftest.py": "import pytest\ndef skip(): pytest.skip('owner')\n",
            "tests/py/test_broken.py": "def broken(:\n",
        },
    )
    result = lint.check_python_tests(repo=repo)
    assert not result.ok
    instead = "declare `on(...)`, a need fixture or `known_bug(...)` instead"
    assert result.output.splitlines() == [
        f"tests/py/conftest.py:2: `pytest.skip`; {instead}",
        f"tests/py/test_a.py:2: `from pytest import importorskip, skip`; {instead}",
        f"tests/py/test_a.py:3: `pytest.skip`; {instead}",
        f"tests/py/test_a.py:4: `pytest.mark.skip`; {instead}",
        f"tests/py/test_a.py:5: `pytest.xfail`; {instead}",
        f"tests/py/test_a.py:6: `pytest.mark.xfail`; {instead}",
        f"tests/py/test_a.py:7: `pytest.importorskip`; {instead}",
        f"tests/py/test_a.py:8: `pytest.mark.skipif`; {instead}",
        "tests/py/test_broken.py:1: does not parse: invalid syntax",
    ]


def test_python_tests_keeps_process_environment_and_executable_name_owners(tmp_path):
    """*Catches* a second process launcher, environment reader or `.exe` spelling, and a `legacy` import."""
    faulty = (
        "import os, subprocess\n"
        "from subprocess import Popen\n"
        "subprocess.run(['x'])\n"
        "os.execv('x', ['x'])\n"
        "home = os.environ['HOME']\n"
        "name = 'lean' + '.exe'\n"
        "from beam_test import legacy\n"
        "subprocess.TimeoutExpired\n"
        "'subprocess.run in a string'\n"
    )
    owners = {f"tests/beam_test/{name}": faulty for name in ("processes.py", "env.py", "sdk.py", "legacy.py")}
    repo = _write(tmp_path, {"tests/beam_test/helper.py": faulty, **owners})
    result = lint.check_python_tests(repo=repo)
    lines = result.output.splitlines()
    assert [line for line in lines if line.startswith("tests/beam_test/helper.py")] == [
        "tests/beam_test/helper.py:2: `from subprocess import Popen` starts a process;"
        " use `processes.run`/`Owned` (tests: the `spawn` fixture)",
        "tests/beam_test/helper.py:3: `subprocess.run` starts a process;"
        " use `processes.run`/`Owned` (tests: the `spawn` fixture)",
        "tests/beam_test/helper.py:4: `os.execv` starts a process;"
        " use `processes.run`/`Owned` (tests: the `spawn` fixture)",
        "tests/beam_test/helper.py:5: `os.environ`;"
        " only `env` reads the host environment (tests: `monkeypatch.setenv`)",
        "tests/beam_test/helper.py:6: spells the `.exe` suffix; use `sdk.exe(name)`",
        "tests/beam_test/helper.py:7: imports `beam_test.legacy`, which only retiring callers may use",
    ]
    # Each owner may do its own thing; `legacy` is exempt.
    assert not any(line.startswith("tests/beam_test/legacy.py") for line in lines)
    assert not any("starts a process" in line for line in lines if line.startswith("tests/beam_test/processes.py"))
    assert not any("os.environ" in line for line in lines if line.startswith("tests/beam_test/env.py"))
    assert not any("spells the" in line for line in lines if line.startswith("tests/beam_test/sdk.py"))


def test_review_refs_reject_private_notes_in_code(tmp_path, spawn):
    repo = _write(
        tmp_path, {"a.py": "# see review/TODO.md\nok = 'preview/x'\n", "notes.md": "review/ is fine in docs\n"}
    )
    assert spawn.run(["git", "init", "-q"], cwd=repo, timeout=30).returncode == 0
    result = lint.check_review_refs(repo=repo)
    assert result.output.splitlines() == ["a.py:1: refers to the private `review/` notes"]


def test_runtime_boundary_reports_the_import_chain(tmp_path, monkeypatch):
    monkeypatch.setattr(lint, "_BOUNDARIES", ((("Beam.Core",), ("Beam.Install",), "core imports no installer"),))
    repo = _write(
        tmp_path,
        {
            "Beam/Core.lean": "import Beam.Middle -- comment\n",
            "Beam/Middle.lean": "public import Beam.Install.Step\n",
            "Beam/Install/Step.lean": "",
        },
    )
    result = lint.check_runtime_boundary(repo=repo)
    assert result.output.splitlines() == ["core imports no installer: Beam.Core -> Beam.Middle -> Beam.Install.Step"]
