# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Select Beam's test suites and connect their shared prerequisites."""

import argparse
import sys

from . import REPO_ROOT
from .fast_suite import fast_steps
from .host_skips import require_loopback
from .lint import CHECKS
from .lsp_suite import lsp_steps
from .preflight import FIXTURE_TOOLCHAIN_MARKER, REPO_TOOLCHAIN_MARKER, admit_pinned_sdk, read_selector
from .runner import Runner, Step, SuiteContext
from .slow_suite import slow_steps
from .test_env import require_unoptimized_python, scratch_base, startup_environment

# The installer suite stages several complete installations in one step.
_INSTALL_TIMEOUT = 3600
SUITES = ("unit", "fast", "slow", "lsp", "install", "maintainer", "lint", "all")
# Every `lint.CHECKS` entry runs in `lint`; these also run in the suites named here.
LINT_ALSO = {"markdown": {"fast"}, "daemon-safety": {"unit", "fast"}, "task-priority": {"unit", "fast"}}


def parse_args(argv):
    parser = argparse.ArgumentParser(prog="beam-test", description=__doc__, allow_abbrev=False)
    parser.add_argument(
        "suites", nargs="+", choices=SUITES, metavar="SUITE", help=f"one or more of {', '.join(SUITES)}"
    )
    unit = parser.add_argument_group("unit options", "Adjust the Python run when `unit` is the only suite.")
    unit.add_argument("-k", metavar="EXPRESSION")
    unit.add_argument("-q", action="count", default=0)
    unit.add_argument("-v", action="count", default=0)
    unit.add_argument("-x", action="store_true")
    unit.add_argument("--durations", type=int)
    result = parser.parse_args(argv)
    if len(set(result.suites)) != len(result.suites):
        parser.error("name each suite once")
    if "all" in result.suites and len(result.suites) > 1:
        parser.error("`all` already selects every suite")
    if result.suites != ["unit"] and (
        result.k is not None or result.q or result.v or result.x or result.durations is not None
    ):
        parser.error("-k, -q, -v, -x and --durations apply only when `unit` is the only suite")
    if result.durations is None:
        result.durations = 5
    elif result.durations < 0:
        parser.error("--durations must be nonnegative")
    return result


def _pytest_unit(ctx, args=None):
    options = ["--durations", str(args.durations if args else 5)]
    if args:
        options.extend(["-q"] * args.q + ["-v"] * args.v)
        if args.k is not None:
            options.extend(["-k", args.k])
        if args.x:
            options.append("-x")
    else:
        options.append("-q")
    ctx.pytest("unit", *options)


def _admit(ctx, name, marker):
    selector = read_selector(ctx.repo, marker)
    sdk = next((sdk for pinned, sdk in ctx.sdks.values() if pinned == selector), None)
    if sdk is None:
        sdk = admit_pinned_sdk(selector, ctx.source)
    ctx.sdks[name] = (selector, sdk)


def _lint_step(ctx, check):
    return Step(f"lint.{check}", lambda: ctx.run(sys.executable, "-m", "beam_test.lint", "--check", check))


def _shared_steps(ctx, args, selected):
    """Each shared check, in run order, with the suites that run it."""
    return [
        ({"unit", "fast", "slow", "lsp"}, Step("sdk.repo", lambda: _admit(ctx, "repo", REPO_TOOLCHAIN_MARKER))),
        ({"slow"}, Step("sdk.fixture", lambda: _admit(ctx, "fixture", FIXTURE_TOOLCHAIN_MARKER))),
        ({"fast", "slow"}, Step("loopback", require_loopback)),
        *(({"lint", *LINT_ALSO.get(check, ())}, _lint_step(ctx, check)) for check in CHECKS),
        (
            {"fast", "maintainer"},
            Step("defensive-isolation", lambda: ctx.run("bash", "tests/test-validate-defensive.sh")),
        ),
        ({"maintainer"}, Step("maintainer.macos-profile", lambda: ctx.run(sys.executable, "tests/test-ci-macos.py"))),
        (
            {"maintainer"},
            Step(
                "maintainer.macos-platform-driver",
                lambda: ctx.run(sys.executable, "tests/test-macos-platform-driver.py"),
            ),
        ),
        ({"unit", "fast"}, Step("python.unit", lambda: _pytest_unit(ctx, args if selected == {"unit"} else None))),
        # Fast runs the pure cases with its runtime cases, from its own build.
        (
            set() if "fast" in selected else {"unit"},
            Step("unit.build", lambda: ctx.build("beam-fast-test"), ("sdk.repo",)),
        ),
        (set() if "fast" in selected else {"unit"}, Step("lean.pure", lambda: ctx.lean_cases("pure"), ("unit.build",))),
    ]


def run_suite(suites, args, repo, scratch_base, source):
    runner = Runner()
    try:
        _run_selected(runner, suites, args, repo, scratch_base, source)
    except KeyboardInterrupt:
        # Each suite context has already removed or retained its scratch while unwinding.
        runner.summary()
        print("[beam-test] interrupted; later steps did not run", file=sys.stderr, flush=True)
        return 130
    return runner.summary()


def _run_selected(runner, suites, args, repo, scratch_base, source):
    sdks = {}
    selected = set(SUITES[:-1]) if "all" in suites else set(suites)

    def context(name):
        return SuiteContext(name, repo, scratch_base, source, runner, sdks)

    with context("checks") as ctx:
        runner.execute([step for suites, step in _shared_steps(ctx, args, selected) if suites & selected])

    for name, make_steps in (
        ("fast", fast_steps),
        ("slow", lambda ctx: slow_steps(ctx, include_installer_checks="install" not in selected)),
        ("lsp", lsp_steps),
    ):
        if name in selected:
            with context(name) as ctx:
                runner.execute(make_steps(ctx))
    if "install" in selected:
        # Keep the installer's cleanup and retained evidence in its own scratch lifecycle.
        with context("installer") as ctx:
            runner.execute(
                [
                    Step(
                        "install",
                        lambda: ctx.run(
                            "bash", "tests/test-beam-install.sh", phase="construction", timeout=_INSTALL_TIMEOUT
                        ),
                    )
                ]
            )


def validate_repo(repo):
    for marker in ("lakefile.lean", "lean-toolchain", "pyproject.toml", "tests/beam_test/cli.py"):
        if not (repo / marker).is_file():
            raise ValueError(f"{repo} is not a lean-beam test checkout (missing {marker})")


def main(argv=None):
    require_unoptimized_python()
    args = parse_args(argv)
    try:
        validate_repo(REPO_ROOT)
        base = scratch_base()
    except (OSError, ValueError) as error:
        print(f"beam-test: {error}", file=sys.stderr)
        return 2
    source = startup_environment()
    source.pop("BEAM_TEST_INSTALLATION", None)
    return run_suite(args.suites, args, REPO_ROOT, base, source)
