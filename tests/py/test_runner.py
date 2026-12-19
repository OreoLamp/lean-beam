# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""`beam-test`: suite arguments, bounded steps, the summary from records, and the launch script."""

import itertools
import json
import os
import shlex
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest
from beam_test import REPO_ROOT, runner
from beam_test.cases import PLATFORMS
from beam_test.env import case_environment
from beam_test.lint import CHECKS
from beam_test.scratch import write_stub_command


def make_run(tmp_path, *argv):
    return runner.Run(tmp_path, runner.parse_args(["unit", *argv]))


@pytest.mark.parametrize(
    "arguments",
    [
        ["unit", "unit"],
        ["unit", "fast"],
        ["fast", "slow"],
        ["list", "fast"],
        ["unknown"],
        ["unit", "--durations", "-1"],
    ],
)
def test_suite_selection_rejects_ambiguous_requests(arguments):
    with pytest.raises(SystemExit):
        runner.parse_args(arguments)


def test_each_ladder_rung_runs_everything_the_one_before_it_does(tmp_path):
    """*Catches* a rung that drops a level, step or lint check of a cheaper one, so that `slow`
    passing would no longer mean `fast` passes."""
    run = make_run(tmp_path)
    for lower, upper in itertools.pairwise(runner.LADDER):
        assert set(runner.SELECTIONS[lower].levels) < set(runner.SELECTIONS[upper].levels)
        assert runner.SELECTIONS[lower].with_needs <= runner.SELECTIONS[upper].with_needs
        assert set(runner.rungs(lower)) < set(runner.rungs(upper))
        assert set(runner._suite_steps(run, lower)) <= set(runner._suite_steps(run, upper))
    assert runner.rungs("install") == ("install",)


def test_lint_alone_needs_no_sdk(tmp_path, monkeypatch):
    """*Catches* a lint-only run that requires the pinned SDK, which CI's lint job does not install."""

    def no_sdk(*_args):
        raise SystemExit("admitted an SDK")

    monkeypatch.setattr(runner, "admit", no_sdk)
    monkeypatch.setattr(runner, "CHECKS", {"stub": lambda **_options: SimpleNamespace(ok=True, output="")})
    run = make_run(tmp_path)
    assert runner._execute(run, ["lint"]) is None
    assert run.failures == [] and [step[0] for step in run.steps] == ["lint.stub"]
    with pytest.raises(SystemExit, match="admitted an SDK"):
        runner._execute(run, ["unit"])


def test_every_step_names_a_known_suite_once_and_its_retirement():
    steps = runner.FROZEN
    assert len({step.name for step in steps}) == len(steps)
    for step in steps:
        assert step.suite in runner.SUITES and step.retired_by.startswith("T3-"), step
        assert set(step.on) <= set(PLATFORMS), step
    assert all(name in CHECKS for names in runner.LINT.values() for name in names)


def test_frozen_pytest_steps_select_each_fenced_module_once():
    """*Catches* a fenced module that neither step runs, or that both do."""
    steps = {step.name: step for step in runner.FROZEN if step.name.startswith("fenced.")}
    for step in steps.values():
        config = Path(step.command[step.command.index("-c") + 1])
        assert (REPO_ROOT / config).is_file(), step
    everywhere, linux = steps["fenced.pytest"].command, steps["fenced.manifest"].command
    ignored = [arg.removeprefix("--ignore=") for arg in everywhere if arg.startswith("--ignore=")]
    assert everywhere[-1] == "tests/fenced" and ignored == [linux[-1]] and (REPO_ROOT / linux[-1]).is_file()
    assert (steps["fenced.pytest"].on, steps["fenced.manifest"].on) == (("posix",), ("linux",))


def test_a_step_reports_its_exit_status_and_output(tmp_path, spawn, capsys):
    run = make_run(tmp_path)
    assert run.command("passes", [sys.executable, "-c", "print('quiet output')"], quiet=True)
    assert not run.command("fails", [sys.executable, "-c", "import sys; print('evidence'); sys.exit(3)"], quiet=True)
    out = capsys.readouterr().out
    assert "quiet output" not in out and "evidence" in out
    assert run.failures == ["fails: exited 3"]


def test_a_hung_step_is_a_labelled_failure(tmp_path, spawn):
    run = make_run(tmp_path)
    assert not run.command("hung", [sys.executable, "-c", "import time; time.sleep(30)"], timeout=0.2)
    assert run.failures == ["hung: exceeded 0.2s"]


def record(outcome, **fields):
    return {
        "engine": "pytest",
        "id": f"t::{outcome}",
        "level": "inprocess",
        "needs": [],
        "detail": "d",
        "outcome": outcome,
    } | fields


def test_summary_fails_only_for_failures(tmp_path, capsys):
    run = make_run(tmp_path)
    run.records = [record("pass"), record("known-bug", bug="R25", detail="R25: stale\n  trace"), record("host-skip")]
    assert runner.summarize(run) == 0
    out = capsys.readouterr().out
    assert "1 pass, 0 fail, 1 host-skip, 1 known-bug" in out
    assert "known-bug pytest t::known-bug: R25: stale trace" in out
    run.records.append(record("fail"))
    assert runner.summarize(run) == 1


def test_summary_fails_host_skips_when_forbidden_and_failed_steps(tmp_path):
    run = make_run(tmp_path, "--forbid-host-skips")
    run.records = [record("pass"), record("host-skip")]
    assert runner.summarize(run) == 1
    run = make_run(tmp_path)
    run.failures.append("build: exited 1")
    assert runner.summarize(run) == 1


def test_k_is_one_pytest_expression_for_lean_cases_and_steps():
    """Lean case IDs and step names are matched as pytest matches test names: identifiers are
    case-insensitive substrings, combined with `and`, `or`, `not` and parentheses."""
    assert runner.selects("CLI.ENTRY", "cli.entry.help")
    assert runner.selects("cli.entry and not remedy", "cli.entry.help")
    assert not runner.selects("cli.entry and not help", "cli.entry.help")
    assert runner.selects("nothing or (cli and help)", "cli.entry.help")
    with pytest.raises(SystemExit):
        runner.parse_args(["unit", "-k", "cli and"])


def test_k_selects_steps_by_name_and_fails_when_it_selects_nothing(tmp_path, spawn):
    run = make_run(tmp_path, "-k", "lsp.handle-api or no-such-step")
    assert [step.name for step in runner._suite_steps(run, "fast")] == ["lsp.handle-api"]
    # pytest selecting none of its cases under `-k` is accepted; the run as a whole must select something.
    assert run.command("empty", [sys.executable, "-c", "import sys; sys.exit(5)"], accepted=(0, 5))
    assert runner.summarize(run) == 1 and run.failures == []
    run.records = [record("pass")]
    assert runner.summarize(run) == 0
    assert runner.summarize(make_run(tmp_path)) == 0


def test_a_step_for_another_platform_is_neither_run_nor_reported(tmp_path, monkeypatch):
    elsewhere = "windows" if os.name == "posix" else "posix"
    here = runner.Step("fast", "here", (sys.executable, "-c", ""), "T3-1")
    monkeypatch.setattr(runner, "FROZEN", [here, runner.Step("fast", "there", ("absent",), "T3-1", on=(elsewhere,))])
    run = make_run(tmp_path)
    assert runner._suite_steps(run, "fast") == [here]
    # Its name selects nothing under `-k`, as a case for another platform would not be collected.
    assert runner._suite_steps(make_run(tmp_path, "-k", "there"), "fast") == []


def test_launcher_selects_its_checkout_and_sanitizes_before_uv(tmp_path, spawn):
    """The launcher runs before uv resolves anything, so only its own cleanup protects that choice."""
    leaks = [
        "UV_PROJECT",
        "UV_PROJECT_ENVIRONMENT",
        "UV_WORKING_DIR",
        "UV_CONFIG_FILE",
        "UV_ENV_FILE",
        "VIRTUAL_ENV",
        "UV_NO_PROJECT",
        "UV_ISOLATED",
        "SHELLOPTS",
        "BASHOPTS",
        "BASH_ENV",
        "ENV",
        "PYTHONPYCACHEPREFIX",
    ]
    fake_uv = (
        "import os, sys\n"
        f"for key in {leaks!r}:\n"
        "    if key in os.environ:\n"
        "        sys.exit(f'leaked {key}')\n"
        "print(os.getcwd(), os.environ.get('UV_CACHE_DIR', ''), *sys.argv[1:], sep='\\n')\n"
    )
    # In a relative PATH entry: it names a directory of the caller's, not of the checkout.
    write_stub_command(tmp_path / "bin", "uv", fake_uv)
    before_uv = tmp_path / "before-uv"
    hook = tmp_path / "hook.sh"
    hook.write_text(f"touch -- {shlex.quote(str(before_uv))}\n", encoding="utf-8")
    env = {
        **case_environment(tmp_path / "env"),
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
        "PATH": f"bin{os.pathsep}{case_environment(tmp_path / 'env')['PATH']}",
        "UV_CACHE_DIR": str(tmp_path / "declared-cache"),
        "UV_NO_PROJECT": "1",
        "UV_ISOLATED": "1",
        "SHELLOPTS": "xtrace",
        "BASHOPTS": "extdebug",
        "BASH_ENV": str(hook),
        "ENV": str(hook),
    }
    # Started as documented: through an interpreter, which Windows needs (it runs no shebang).
    launch = spawn.run(
        [sys.executable, REPO_ROOT / "scripts/beam-test.py", "unit", "-q"], cwd=tmp_path, env=env, timeout=15
    )
    assert launch.returncode == 0, f"the launcher ran the fake uv\n{launch.stdout}\n{launch.stderr}"
    assert launch.stdout.splitlines() == [
        str(REPO_ROOT),
        str(tmp_path / "declared-cache"),
        "--no-config",
        "run",
        "--locked",
        "--no-env-file",
        "--project",
        str(REPO_ROOT),
        "beam-test",
        "unit",
        "-q",
    ]
    assert not launch.stderr and not before_uv.exists(), launch.stderr


def _phase_two(monkeypatch, run, *, unavailable):
    """Run `fast`'s engines with phase 1 and the lanes stubbed; return the lanes that ran."""
    ran = []
    monkeypatch.setattr(runner, "_build", lambda run, targets, sdk: True)
    monkeypatch.setattr(runner, "unavailable", lambda needs, scratch: unavailable)
    monkeypatch.setattr(runner, "_lint", lambda run, names: True)
    monkeypatch.setattr(runner, "_listed", lambda run, chosen: [])
    monkeypatch.setattr(runner, "_pytest_listed", lambda run, name, options: [])
    for lane in ("_lean", "_pytest", "_steps"):
        monkeypatch.setattr(runner, lane, lambda *args, lane=lane: ran.append(lane))
    runner._engines(run, "fast", None)
    return ran


def test_phase_two_depends_on_its_own_phase_one_not_on_earlier_failures(tmp_path, monkeypatch):
    """*Catches* a suite skipped because another suite, or a concurrent lint check, failed first."""
    run = make_run(tmp_path)
    run.failures.append("lint.markdown: failed")
    assert sorted(_phase_two(monkeypatch, run, unavailable={"zip": "absent"})) == ["_lean", "_pytest", "_steps"]
    run = make_run(tmp_path)
    assert _phase_two(monkeypatch, run, unavailable={"loopback": "blocked"}) == []
    assert run.failures == ["need loopback: blocked"]


def test_only_the_needs_of_selected_cases_are_checked_and_each_keeps_its_reason(tmp_path, monkeypatch):
    """*Catches* a run refused for a need no selected case declares (a sandboxed host without
    loopback running one pure case), or a host skip that loses why the need is unavailable."""
    checked = []

    def unavailable(needs, scratch):
        checked.append(needs)
        return {"zip": "install `zip`"}

    monkeypatch.setattr(runner, "unavailable", unavailable)
    monkeypatch.setattr(runner, "_listed", lambda run, chosen: [{"id": "lean.case", "needs": ["zip"]}])
    monkeypatch.setattr(runner, "_pytest_listed", lambda run, name, options: [{"id": "t", "needs": ["bash"]}])
    run = make_run(tmp_path, "-k", "case")
    assert runner._selected(run, "fast") == (
        ["--level", "pure,inprocess,process"],
        [{"id": "lean.case", "needs": ["zip"]}],
        {"zip": "install `zip`"},
        ["t"],
    )
    assert checked == [{"zip", "bash"}]
    assert runner._selected(run, "unit")[2:] == ({}, None) and len(checked) == 1


def test_an_interrupt_kills_running_commands_and_starts_no_more(tmp_path, monkeypatch, spawn):
    """*Catches* an interrupted run that waits for its lanes, or whose lanes keep starting steps."""
    killed = []
    monkeypatch.setattr(runner.processes, "kill_active", lambda: killed.append(True))
    run = make_run(tmp_path)
    with pytest.raises(KeyboardInterrupt), runner._lanes(run):
        raise KeyboardInterrupt
    assert killed == [True]
    assert not run.command("later", [sys.executable, "-c", "raise SystemExit(5)"])
    assert run.failures == []


def test_forbidding_host_skips_reaches_every_command(tmp_path, spawn, capsys):
    """*Catches* retiring steps whose own host skips pass silently under `--forbid-host-skips`."""
    show = [sys.executable, "-c", "import os; print('forbid=' + os.environ.get('BEAM_TEST_FORBID_HOST_SKIPS', ''))"]
    make_run(tmp_path / "allowed").command("allowed", show)
    make_run(tmp_path / "forbidden", "--forbid-host-skips").command("forbidden", show)
    out = capsys.readouterr().out
    assert "forbid=\n" in out and "forbid=1\n" in out


def test_each_suite_in_a_run_contributes_its_records_and_evidence_once(tmp_path, monkeypatch):
    """*Catches* suites sharing one appended report, which recounts earlier suites' cases, or one
    pytest scratch, which a later suite's session clears with an earlier suite's evidence."""
    run = make_run(tmp_path)
    basetemps = set()

    def command(name, argv, **_options):
        basetemps.add(argv[argv.index("--basetemp") + 1])
        report = Path(argv[argv.index("--beam-report") + 1])
        with report.open("a", encoding="utf-8") as lines:
            lines.write('{"engine": "pytest", "outcome": "pass"}\n')
        return True

    monkeypatch.setattr(run, "command", command)
    for suite in ("unit", "fast", "slow"):
        runner._pytest(run, suite, {}, 1, None)
    assert len(run.records) == len(basetemps) == 3


def test_a_stopped_engine_names_its_unfinished_case_and_counts_the_rest(tmp_path, monkeypatch):
    """*Catches* an engine that hangs or panics mid-run reported only as a failed step, with the case
    it was running unnamed and the cases after it silently missing from the counts."""
    run = make_run(tmp_path)
    listed = ["a.done", "b.hangs", "c.later", "d.later"]

    def command(name, argv, **_options):
        report = Path(argv[argv.index("--report") + 1])
        lines = [
            '{"engine": "lean", "id": "a.done", "level": "pure", "needs": [], "outcome": "started"}',
            '{"engine": "lean", "id": "a.done", "level": "pure", "needs": [], "outcome": "pass", "detail": ""}',
            '{"engine": "lean", "id": "b.hangs", "level": "inprocess", "needs": [], "outcome": "started"}',
        ]
        report.write_text("\n".join(lines) + "\n", encoding="utf-8")
        return False

    monkeypatch.setattr(run, "command", command)
    monkeypatch.setattr(runner, "_listed", lambda run, chosen: [{"id": case, "needs": []} for case in listed])
    chosen, cases = runner._lean_selection(run, "unit")
    runner._lean(run, "unit", chosen, [case["id"] for case in cases], 1, {}, tmp_path / "sdk")
    assert [(r["id"], r["outcome"]) for r in run.records] == [("a.done", "pass"), ("b.hangs", "fail")]
    assert "unfinished" in run.records[1]["detail"] and run.records[1]["level"] == "inprocess"
    assert run.failures == ["lean.0: 2 selected case(s) never ran, from c.later"]


def test_a_successful_engine_must_record_each_case_of_its_share_exactly_once(tmp_path, monkeypatch):
    """*Catches* a shard that exits 0 while a case of its share has no record (its filters and the
    runner's listing disagree), or with a repeated or unselected record."""
    run = make_run(tmp_path)

    def command(name, argv, **_options):
        report = Path(argv[argv.index("--report") + 1])
        lines = [
            json.dumps({"engine": "lean", "id": case, "level": "pure", "needs": [], "outcome": "pass"})
            for case in ("a.twice", "a.twice", "c.foreign")
        ]
        report.write_text("\n".join(lines) + "\n", encoding="utf-8")
        return True

    monkeypatch.setattr(run, "command", command)
    runner._lean_shard(run, "unit", 0, ["a.twice", "b.missing"], [], {}, tmp_path / "sdk")
    assert run.failures == [
        "lean.0: 1 selected case(s) never ran, from b.missing",
        "lean.0: unselected or repeated record(s) for a.twice, c.foreign",
    ]


def test_a_pytest_session_that_passes_without_its_report_fails(tmp_path, monkeypatch):
    run = make_run(tmp_path)
    monkeypatch.setattr(run, "command", lambda name, argv, **_options: True)
    runner._pytest(run, "unit", {}, 1, None)
    assert run.failures == ["pytest: passed without writing its records"]


def test_a_pytest_session_keeps_the_runs_scratch_root(tmp_path, monkeypatch):
    """*Catches* the session losing `BEAM_TEST_TMP_ROOT`, which a case environment drops: the
    `toolchains` fixture would then keep its incremental build under the platform default instead."""
    scratch = tmp_path / "root" / "beam-test-run"
    scratch.mkdir(parents=True)
    run = runner.Run(scratch, runner.parse_args(["slow"]))
    seen = {}

    def command(name, argv, *, owned, **_options):
        seen.update(case_environment(tmp_path / "env", owned, source={runner.SCRATCH_ROOT: "/elsewhere"}))
        Path(argv[argv.index("--beam-report") + 1]).write_text("", encoding="utf-8")
        return True

    monkeypatch.setattr(run, "command", command)
    runner._pytest(run, "slow", {}, 1, None)
    assert seen[runner.SCRATCH_ROOT] == str(tmp_path / "root")


@pytest.mark.parametrize("stop", [False, True])
def test_a_pytest_session_must_record_each_test_its_inventory_listed(tmp_path, monkeypatch, stop):
    """*Catches* a session that collects differently from the inventory that chose the run's needs
    (a test that disappears between them passes unseen), and a `-x` stop reported as a lost test."""
    run = make_run(tmp_path, *(["-x"] if stop else []))

    def command(name, argv, **_options):
        report = Path(argv[argv.index("--beam-report") + 1])
        outcome = "fail" if stop else "pass"
        report.write_text(json.dumps({"engine": "pytest", "id": "t::a", "outcome": outcome}) + "\n", encoding="utf-8")
        return not stop

    monkeypatch.setattr(run, "command", command)
    runner._pytest(run, "fast", {}, 1, ["t::a", "t::b"])
    reason = "did not run after -x stopped pytest" if stop else "never ran"
    assert run.failures == [f"pytest: 1 selected case(s) {reason}, from t::b"]


def test_jobs_split_evenly_but_never_to_engines_without_cases():
    """*Catches* a split that leaves pytest without a process, or holds processes for engines that
    have no Lean case to run while pytest could use them."""
    split = [runner.shares(jobs, cases) for jobs, cases in ((1, 9), (2, 9), (5, 9), (12, 9), (12, 2), (12, 0))]
    assert split == [(1, 1), (1, 1), (3, 2), (6, 6), (2, 10), (0, 12)]


def test_jobs_default_to_the_cpus_that_memory_allows(monkeypatch):
    """*Catches* a default that ignores memory."""
    monkeypatch.setattr(runner.os, "process_cpu_count", lambda: 12)
    defaults = []
    for gib in (64, 5, 0):
        monkeypatch.setattr(runner.psutil, "virtual_memory", lambda gib=gib: SimpleNamespace(available=gib << 30))
        defaults.append(runner.default_jobs())
    assert defaults == [12, 5, 1]


def test_jobs_split_the_lean_cases_into_disjoint_engine_processes(tmp_path, monkeypatch):
    """*Catches* engine processes that run a case twice or not at all, share a report or
    scratch, or blame a stopped process's unrun cases on another."""
    run = make_run(tmp_path, "--jobs", "6")
    listed = [f"case.{index}" for index in range(7)]
    shards = {}

    def command(name, argv, **_options):
        cases = Path(argv[argv.index("--cases") + 1]).read_text(encoding="utf-8").split()
        shards[name] = (cases, argv[argv.index("--report") + 1], argv[argv.index("--scratch") + 1])
        # `lean.1` stops in its first case; the others finish theirs.
        ran = cases[:1] if name == "lean.1" else cases
        lines = [
            json.dumps({"engine": "lean", "id": case, "level": "inprocess", "needs": [], "outcome": outcome})
            for case in ran
            for outcome in ("started", "pass")
        ]
        if name == "lean.1":
            lines.pop()
        Path(argv[argv.index("--report") + 1]).write_text("\n".join(lines) + "\n", encoding="utf-8")
        return name != "lean.1"

    monkeypatch.setattr(run, "command", command)
    monkeypatch.setattr(runner, "_listed", lambda run, chosen: [{"id": case, "needs": []} for case in listed])
    chosen, cases = runner._lean_selection(run, "unit")
    ids = [case["id"] for case in cases]
    runner._lean(run, "unit", chosen, ids, runner.shares(6, len(ids))[0], {}, tmp_path / "sdk")
    assert sorted(shards) == ["lean.0", "lean.1", "lean.2"]
    assert sorted(case for cases, _, _ in shards.values() for case in cases) == listed
    assert len({report for _, report, _ in shards.values()}) == len({scratch for _, _, scratch in shards.values()}) == 3
    outcomes = {record["id"]: record["outcome"] for record in run.records}
    assert len(run.records) == 6 and outcomes.pop("case.1") == "fail"
    assert set(outcomes.values()) == {"pass"}
    assert run.failures == ["lean.1: 1 selected case(s) never ran, from case.4"]


@pytest.mark.on("posix")
def test_a_passing_run_whose_scratch_resists_removal_fails(tmp_path, monkeypatch, capsys):
    """*Catches* a passing run leaving its scratch behind unreported. A directory without write
    permission resists removal on POSIX."""
    monkeypatch.setenv(runner.SCRATCH_ROOT, str(tmp_path))
    locked = []

    def execute(run, _suites):
        (run.scratch / "locked" / "entry").mkdir(parents=True)
        locked.append(run.scratch / "locked")
        locked[0].chmod(0o500)

    monkeypatch.setattr(runner, "_execute", execute)
    monkeypatch.setattr(runner, "Cleanliness", lambda: SimpleNamespace(changes=list))
    try:
        assert runner.main(["lint"]) == 1
    finally:
        locked[0].chmod(0o700)
    assert "the run's scratch could not be removed" in capsys.readouterr().err


def test_a_listing_cut_short_by_its_reader_ends_quietly_and_keeps_no_scratch(tmp_path, monkeypatch):
    """*Catches* `beam-test list | head` ending in a traceback with its scratch left behind."""
    monkeypatch.setenv(runner.SCRATCH_ROOT, str(tmp_path))
    monkeypatch.setattr(runner, "_execute", lambda _run, _suites: [{"id": "case"}])
    monkeypatch.setattr(runner, "Cleanliness", lambda: SimpleNamespace(changes=list))
    reader, writer = os.pipe()
    os.close(reader)
    with os.fdopen(writer, "w", encoding="utf-8") as closed:
        monkeypatch.setattr(sys, "stdout", closed)
        assert runner.main(["list"]) == 0
    assert list(tmp_path.iterdir()) == []
