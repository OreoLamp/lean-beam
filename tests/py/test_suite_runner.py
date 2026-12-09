# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import os
import shlex
import subprocess
import sys
from pathlib import Path

import pytest
from beam_test import cli, lsp_suite
from beam_test.runner import CommandFailed, Runner, Step, SuiteContext

pytestmark = pytest.mark.unit
REPO = Path(__file__).resolve().parents[2]


@pytest.mark.parametrize(
    "arguments",
    [
        ("-m", "integration"),
        ("-mintegration",),
        ("-c", "/other/pytest.ini"),
        ("--rootdir=/other",),
        ("-o", "python_files=other.py"),
        ("-p", "other_plugin"),
        ("/other/test.py",),
    ],
)
def test_unit_rejects_pytest_discovery_overrides(arguments):
    with pytest.raises(SystemExit) as error:
        cli.parse_args(["unit", *arguments])
    assert error.value.code == 2


def test_unit_collects_from_the_selected_checkout_with_conflicting_ambient_settings(tmp_path, monkeypatch, capsys):
    checkout = tmp_path / "checkout"
    tests = checkout / "tests"
    tests.mkdir(parents=True)
    (checkout / "pyproject.toml").write_text(
        '[tool.pytest.ini_options]\ntestpaths = ["tests"]\nmarkers = ["unit", "integration"]\n', encoding="utf-8"
    )
    (tests / "test_sentinels.py").write_text(
        "import pytest\n"
        "@pytest.mark.unit\ndef test_selected():\n    print('unit sentinel ran')\n"
        "@pytest.mark.integration\ndef test_wrong_layer():\n    pytest.fail('integration sentinel ran')\n",
        encoding="utf-8",
    )
    outside = tmp_path / "other"
    outside.mkdir()
    (outside / "pytest.ini").write_text("[pytest]\naddopts = -m integration\n", encoding="utf-8")
    monkeypatch.chdir(outside)
    source = {
        **os.environ,
        "PYTEST_ADDOPTS": "-m integration",
        "PYTEST_PLUGINS": "nonexistent_external_plugin",
        "PYTEST_DISABLE_PLUGIN_AUTOLOAD": "0",
    }
    args = cli.parse_args(["unit", "-q", "--durations", "2"])
    with SuiteContext("unit-sentinel", checkout, tmp_path, source, Runner(), {}) as ctx:
        cli._pytest_unit(ctx, args)
    assert "1 passed, 1 deselected" in capsys.readouterr().out


@pytest.mark.parametrize(("body", "exit_code"), [("assert False, 'sentinel failed'", 1), ("pass", 5)])
def test_pytest_failure_or_empty_selection_fails_its_step(tmp_path, body, exit_code, capsys):
    checkout = tmp_path / "checkout"
    checkout.mkdir()
    (checkout / "pyproject.toml").write_text(
        '[tool.pytest.ini_options]\nmarkers = ["component", "unit"]\n', encoding="utf-8"
    )
    mark = "component" if exit_code == 1 else "unit"
    (checkout / "test_sentinel.py").write_text(
        f"import pytest\n@pytest.mark.{mark}\ndef test_sentinel():\n    {body}\n", encoding="utf-8"
    )

    runner = Runner()
    with SuiteContext("pytest-sentinel", checkout, tmp_path, {}, runner, {}) as ctx:
        runner.execute([Step("python.component", lambda: ctx.pytest("component"))])
        assert runner.outcomes["python.component"].status == "failed"
        assert runner.outcomes["python.component"].detail.endswith(f" exited {exit_code}")
    assert runner.summary() == 1
    assert ("sentinel failed" if exit_code == 1 else "1 deselected") in capsys.readouterr().out


@pytest.mark.skipif(sys.platform != "linux", reason="Linux launch boundary")
def test_launcher_selects_its_checkout_and_sanitizes_before_uv(tmp_path):
    fake_uv = tmp_path / "uv"
    fake_uv.write_text(
        "#!/bin/sh\n"
        "for key in UV_PROJECT UV_PROJECT_ENVIRONMENT UV_WORKING_DIR UV_CONFIG_FILE UV_ENV_FILE VIRTUAL_ENV"
        " UV_NO_PROJECT UV_ISOLATED"
        " SHELLOPTS BASHOPTS BASH_ENV ENV PYTHONPYCACHEPREFIX; do\n"
        '  if printenv "$key" >/dev/null; then echo "leaked $key" >&2; exit 87; fi\n'
        "done\n"
        'printf "%s\\n" "$PWD" "$UV_CACHE_DIR" "$@"\n',
        encoding="utf-8",
    )
    fake_uv.chmod(0o755)
    before_uv = tmp_path / "before-uv"
    hook = tmp_path / "hook.sh"
    hook.write_text(f"touch -- {shlex.quote(str(before_uv))}\n", encoding="utf-8")
    env = {
        **os.environ,
        **dict.fromkeys(
            (
                "UV_PROJECT",
                "UV_PROJECT_ENVIRONMENT",
                "UV_WORKING_DIR",
                "UV_CONFIG_FILE",
                "UV_ENV_FILE",
                "VIRTUAL_ENV",
                "PYTHONPYCACHEPREFIX",
            ),
            str(tmp_path / "foreign"),
        ),
        "PATH": f"{tmp_path}{os.pathsep}{os.environ['PATH']}",
        "UV_CACHE_DIR": str(tmp_path / "declared-cache"),
        "UV_NO_PROJECT": "1",
        "UV_ISOLATED": "1",
        "SHELLOPTS": "xtrace",
        "BASHOPTS": "extdebug",
        "BASH_ENV": str(hook),
        "ENV": str(hook),
    }
    launch = subprocess.run(
        [REPO / "scripts/beam-test.sh", "unit", "-q"],
        cwd=tmp_path,
        env=env,
        capture_output=True,
        text=True,
        timeout=15,
        check=False,
    )
    assert launch.returncode == 0, (launch.stdout, launch.stderr)
    assert launch.stdout.splitlines() == [
        str(REPO),
        str(tmp_path / "declared-cache"),
        "--no-config",
        "run",
        "--locked",
        "--no-env-file",
        "--project",
        str(REPO),
        "beam-test",
        "unit",
        "-q",
    ]
    assert not launch.stderr and not before_uv.exists(), launch.stderr


def test_all_declares_each_shared_case_once(monkeypatch, tmp_path):
    declared = set()

    def record(self, steps):
        for step in steps:
            assert step.name not in declared, step.name
            assert set(step.needs) <= declared, step
            declared.add(step.name)

    monkeypatch.setattr(Runner, "execute", record)
    assert cli.run_suite(["all"], None, REPO, tmp_path, {}) == 0
    assert {
        "python.unit",
        "daemon-safety",
        "task-priority",
        "lean.pure",
        "lean.runtime",
        "lean.loopback",
        "lean.worker",
        "python.component",
        "markdown",
        "maintainer.macos-profile",
        "maintainer.macos-platform-driver",
        "defensive-isolation",
        "codex-harness",
        "shell-lint",
        "python-lint",
        "install",
        "fast.stage",
        "slow.stage",
        "python.slow",
        "lsp.metadata",
        "lsp.build",
    } <= declared
    assert "unit.build" not in declared
    assert "fast.mcp-projection" not in declared
    assert {"slow.install-lock", "slow.install-publication"}.isdisjoint(declared)
    # `lsp.inventory` ties the registered cases to the fixture files; here each one is declared once.
    for kind, cases in (
        ("interactive", lsp_suite.INTERACTIVE_CASES),
        ("scenario", lsp_suite.SCENARIO_CASES),
        ("programmatic", [case[0] for case in lsp_suite.PROGRAMMATIC_CASES]),
    ):
        prefix = f"lsp.{kind}."
        assert {name for name in declared if name.startswith(prefix)} == {prefix + case for case in cases}


def _declared(monkeypatch, tmp_path, suites):
    declared = []
    monkeypatch.setattr(Runner, "execute", lambda self, steps: declared.extend(step.name for step in steps))
    assert cli.run_suite(suites, None, REPO, tmp_path, {}) == 0
    return declared


def test_installer_and_slow_in_one_run_share_the_installer_checks(monkeypatch, tmp_path):
    # The defensive default: the installer leaf already runs publication and lock.
    declared = _declared(monkeypatch, tmp_path, cli.parse_args(["install", "slow"]).suites)
    assert "install" in declared and "slow.stage" in declared
    assert {"slow.install-lock", "slow.install-publication", "shell-lint"}.isdisjoint(declared)
    assert len(declared) == len(set(declared))
    alone = _declared(monkeypatch, tmp_path, ["slow"])
    assert {"slow.install-lock", "slow.install-publication"} <= set(alone)


def test_unit_with_another_suite_keeps_its_pure_cases_unless_fast_runs_them(monkeypatch, tmp_path):
    assert {"unit.build", "lean.pure", "python.unit", "daemon-safety", "task-priority"} <= set(
        _declared(monkeypatch, tmp_path, ["unit", "lint"])
    )
    with_fast = _declared(monkeypatch, tmp_path, ["unit", "fast"])
    assert "unit.build" not in with_fast
    assert (
        with_fast.count("lean.pure")
        == with_fast.count("python.unit")
        == with_fast.count("daemon-safety")
        == with_fast.count("task-priority")
        == 1
    )


def test_macos_workflow_checks_belong_to_maintainer(monkeypatch, tmp_path):
    macos = {"maintainer.macos-profile", "maintainer.macos-platform-driver"}
    assert macos <= set(_declared(monkeypatch, tmp_path, ["maintainer"]))
    assert not any("macos" in step for step in _declared(monkeypatch, tmp_path, ["fast"]))


@pytest.mark.parametrize(
    "arguments",
    [("slow", "slow"), ("all", "lint"), ("lint", "-q"), ("unit", "slow", "-k", "x"), ("fast", "--durations", "3")],
)
def test_suite_selection_rejects_ambiguous_requests(arguments):
    with pytest.raises(SystemExit) as error:
        cli.parse_args(list(arguments))
    assert error.value.code == 2


def test_unit_options_keep_their_defaults_when_omitted():
    args = cli.parse_args(["install", "slow"])
    assert args.suites == ["install", "slow"] and args.durations == 5


@pytest.mark.parametrize(
    ("fault", "blocked", "independent"),
    [
        ("sdk", "fast.build", "daemon-safety"),
        ("stage", "python.integration", "python.component"),
        ("loopback", "lean.loopback", "lean.worker"),
        ("plugin", "lean.worker", "lean.runtime"),
    ],
)
def test_fast_failures_block_only_real_dependencies(tmp_path, monkeypatch, capsys, fault, blocked, independent):
    fault_names = {"sdk": "SDK admission", "stage": "staging", "loopback": "loopback", "plugin": "plugin"}

    def admit(selector, source):
        if fault == "sdk":
            raise SystemExit("test SDK admission error")
        return tmp_path / "sdk"

    def stage(*args, **kwargs):
        if fault == "stage":
            raise OSError("test staging error")

    def loopback():
        if fault == "loopback":
            raise SystemExit("test loopback error")

    monkeypatch.setattr(cli, "admit_pinned_sdk", admit)

    def run(ctx, *command, **kwargs):
        if fault == "plugin" and command[1:] == ("build", "Beam.LSP:shared"):
            raise OSError("test plugin error")

    monkeypatch.setattr(cli, "require_loopback", loopback)
    monkeypatch.setattr("beam_test.fast_suite.stage", stage)
    monkeypatch.setattr("beam_test.fast_suite.prepare_project", lambda *args, **kwargs: None)
    monkeypatch.setattr(SuiteContext, "run", run)
    assert cli.run_suite(["fast"], None, REPO, tmp_path, {}) == 1
    output = capsys.readouterr().out
    assert f"[beam-test] blocked {blocked} (" in output
    assert f"[beam-test] passed {independent} in " in output
    assert f"test {fault_names[fault]} error" in output


def test_slow_requires_both_sdks_before_it_builds(tmp_path, monkeypatch, capsys):
    commands = []
    attempted_markers = []

    def admit(ctx, name, marker):
        attempted_markers.append(marker)
        if name == "fixture":
            raise SystemExit("missing fixture SDK")
        ctx.sdks[name] = ("repo-sdk", tmp_path)

    monkeypatch.setattr(cli, "_admit", admit)
    monkeypatch.setattr(cli, "require_loopback", lambda: None)
    monkeypatch.setattr(SuiteContext, "run", lambda self, *command, **kwargs: commands.append(command))
    assert cli.run_suite(["slow"], None, REPO, tmp_path, {}) == 1
    assert attempted_markers == ["lean-toolchain", "tests/save_olean_project/lean-toolchain"]
    assert commands == [("bash", "tests/test-install-publication.sh"), ("bash", "tests/test-install-lock.sh")]
    assert "[beam-test] blocked slow.build (requires sdk.fixture)" in capsys.readouterr().out


def test_runner_reports_named_skip_before_the_output_tail_and_keeps_later_independent_step(tmp_path, capsys):
    runner = Runner()
    with SuiteContext("failure", REPO, tmp_path, {}, runner, {}) as ctx:
        runner.execute(
            [
                Step(
                    "named",
                    lambda: ctx.run(
                        sys.executable, "-c", "print('host skip case: reason'); print('x' * 1100000)", quiet=True
                    ),
                ),
                Step("fail", lambda: ctx.run(sys.executable, "-c", "raise SystemExit(73)")),
                Step("dependent", lambda: pytest.fail("ran blocked step"), ("fail",)),
                Step("independent", lambda: None),
            ]
        )
    assert runner.summary() == 1
    assert runner.outcomes["named"].skips == ("case: reason",)
    assert runner.outcomes["independent"].status == "passed"
    assert runner.outcomes["dependent"].status == "blocked"
    assert "exited 73" in runner.outcomes["fail"].detail
    assert "host skip named / case: reason" in capsys.readouterr().out


def test_retention_keeps_failed_fixture_while_an_independent_context_cleans_up(tmp_path, capsys):
    runner = Runner()
    with SuiteContext("fast", REPO, tmp_path, {}, runner, {}) as fast:
        evidence = fast.work / "receipt"
        evidence.write_bytes(b"fixture evidence")
        fast.retain()
    with SuiteContext("slow", REPO, tmp_path, {}, runner, {}) as slow:
        other = slow.work
    assert evidence.read_bytes() == b"fixture evidence"
    assert not other.exists()
    assert str(fast.work) in capsys.readouterr().err


def test_forbidden_host_skip_is_failure_without_a_skip_receipt(tmp_path):
    runner = Runner()
    with SuiteContext("forbidden", REPO, tmp_path, {}, runner, {}) as ctx:
        runner.execute(
            [
                Step(
                    "required",
                    lambda: ctx.run(
                        sys.executable,
                        "tests/beam_test/host_skips.py",
                        "sample",
                        "reason",
                        overrides={"BEAM_TEST_FORBID_HOST_SKIPS": "1"},
                    ),
                )
            ]
        )
    assert runner.summary() == 1
    assert runner.outcomes["required"].status == "failed"
    assert runner.outcomes["required"].skips == ()


def test_failed_git_status_is_failure_even_if_stdout_is_empty(tmp_path, monkeypatch):
    runner = Runner()
    with SuiteContext("maintainer", REPO, tmp_path, {}, runner, {}) as ctx:

        def run(*command, **kwargs):
            assert command == ("git", "status", "--short", "--untracked-files=no")
            raise CommandFailed("git exited 128")

        monkeypatch.setattr(ctx, "run", run)
        runner.execute([Step("codex-harness", lambda: cli._codex_harness(ctx))])
    assert runner.outcomes["codex-harness"].status == "failed"
    assert runner.outcomes["codex-harness"].skips == ()


def test_fast_retains_component_failure_and_runs_later_steps(tmp_path, monkeypatch, capsys):
    def run(ctx, *command, **kwargs):
        if command[1:3] == ("-m", "pytest") and "component" in command:
            (ctx.work / "save-receipt").write_text("failing owner settled", encoding="utf-8")
            raise CommandFailed("pytest exited 1")

    monkeypatch.setattr(cli, "admit_pinned_sdk", lambda *args: tmp_path / "sdk")
    monkeypatch.setattr(cli, "require_loopback", lambda: None)
    monkeypatch.setattr("beam_test.fast_suite.stage", lambda *args, **kwargs: None)
    monkeypatch.setattr("beam_test.fast_suite.prepare_project", lambda *args, **kwargs: None)
    monkeypatch.setattr(SuiteContext, "run", run)
    assert cli.run_suite(["fast"], None, REPO, tmp_path, {}) == 1
    (receipt,) = tmp_path.glob("beam-fast-*/save-receipt")
    assert receipt.read_text(encoding="utf-8") == "failing owner settled"
    assert "[beam-test] passed python.integration in " in capsys.readouterr().out


def test_installer_failure_retains_the_installers_owned_evidence(tmp_path, monkeypatch, capsys):
    evidence = tmp_path / "installer-owned" / "receipt"

    def run(ctx, *command, **kwargs):
        assert command == ("bash", "tests/test-beam-install.sh")
        env = ctx.env(kwargs["phase"])
        assert env["BEAM_TEST_TMP_ROOT"] == str(tmp_path)
        evidence.parent.mkdir()
        evidence.write_bytes(b"installer retained unconfirmed cleanup")
        raise CommandFailed("installer exited 23")

    monkeypatch.setattr(SuiteContext, "run", run)
    assert cli.run_suite(["install"], None, REPO, tmp_path, {"BEAM_TEST_TMP_ROOT": str(tmp_path)}) == 1
    assert evidence.read_bytes() == b"installer retained unconfirmed cleanup"
    assert not list(tmp_path.glob("beam-installer-*"))
    assert "installer exited 23" in capsys.readouterr().out


def test_lint_runs_markdown_after_shell_lint_fails(tmp_path, monkeypatch, capsys):
    invoked = []

    def run(self, *command, **kwargs):
        invoked.append(command)
        if command == ("bash", "scripts/lint-shell.sh"):
            raise CommandFailed("shell lint exited 1")

    monkeypatch.setattr(SuiteContext, "run", run)
    assert cli.run_suite(["lint"], None, REPO, tmp_path, {}) == 1
    assert invoked == [
        ("bash", "scripts/lint-shell.sh"),
        (sys.executable, "-m", "beam_test.lint", "--check", "python"),
        ("bash", "scripts/check-markdown-links.sh"),
        ("bash", "scripts/check-daemon-safety.sh"),
        ("bash", "scripts/check-task-priority.sh"),
    ]
    assert "[beam-test] passed markdown in " in capsys.readouterr().out
