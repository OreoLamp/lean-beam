# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Execute ordered test steps and own their subprocess environments and diagnostics."""

import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable
from dataclasses import dataclass
from functools import cached_property
from pathlib import Path

from .process_watchdog import run_with_watchdog
from .test_env import apply_overrides, prepare_construction_environment, prepare_execution_environment


@dataclass(frozen=True)
class Step:
    name: str
    action: Callable[[], None]
    needs: tuple[str, ...] = ()


@dataclass(frozen=True)
class Outcome:
    status: str
    detail: str = ""
    skips: tuple[str, ...] = ()


class Skipped(Exception):
    """The entire step was inapplicable on this host."""


class CommandFailed(Exception):
    """The subprocess has already printed its captured output."""


class Runner:
    def __init__(self):
        self.outcomes: dict[str, Outcome] = {}
        self.skips: list[str] = []

    def execute(self, steps):
        for step in steps:
            if step.name in self.outcomes:
                raise ValueError(f"duplicate step {step.name}")
            blocked = [name for name in step.needs if self.outcomes[name].status != "passed"]
            if blocked:
                self.outcomes[step.name] = Outcome("blocked", ", ".join(blocked))
                print(f"[beam-test] blocked {step.name} (requires {', '.join(blocked)})", flush=True)
                continue

            print(f"[beam-test] {step.name}", flush=True)
            start = time.monotonic()
            self.skips.clear()
            try:
                step.action()
            except Skipped as error:
                status, detail = "skipped", str(error)
            except SystemExit as error:
                status, detail = ("passed", "") if error.code in (0, None) else ("failed", str(error))
            except Exception as error:  # noqa: BLE001 - independent test steps still have to run
                status, detail = "failed", f"{type(error).__name__}: {error}"
            else:
                status, detail = "passed", ""
            self.outcomes[step.name] = Outcome(status, detail, tuple(self.skips))
            suffix = f" ({detail})" if detail else ""
            print(f"[beam-test] {status} {step.name} in {time.monotonic() - start:.2f}s{suffix}", flush=True)

    def summary(self):
        counts = {
            status: sum(outcome.status == status for outcome in self.outcomes.values())
            for status in ("passed", "failed", "blocked", "skipped")
        }
        print("[beam-test] " + ", ".join(f"{count} {status}" for status, count in counts.items()))
        for name, result in self.outcomes.items():
            if result.status != "passed":
                print(f"  {result.status} {name}: {result.detail}")
            for skip in result.skips:
                print(f"  host skip {name} / {skip}")
        return int(bool(counts["failed"] or counts["blocked"]))


def _named_skips(*streams):
    for stream in streams:
        at_start = True
        while line := stream.readline(65536):
            if at_start and line.startswith("host skip ") and not line.startswith("host skip forbidden:"):
                truncated = len(line) == 65536 and not line.endswith("\n")
                yield line.removeprefix("host skip ").rstrip() + (" …" if truncated else "")
            at_start = line.endswith("\n")


def _output(stdout, stderr):
    if stdout:
        print(stdout, file=sys.stdout, end="" if stdout.endswith("\n") else "\n", flush=True)
    if stderr:
        print(stderr, file=sys.stderr, end="" if stderr.endswith("\n") else "\n", flush=True)


class SuiteContext:
    """One suite owns its scratch paths, execution phase, and any retained evidence."""

    def __init__(self, name, repo, scratch_base, source, runner, sdks):
        self.name = name
        self.repo = repo
        self.scratch_base = scratch_base
        self.source = source
        self.runner = runner
        self.sdks = sdks
        self._retain = False

    @cached_property
    def work(self):
        path = Path(tempfile.mkdtemp(prefix=f"beam-{self.name}-", dir=self.scratch_base)).resolve()
        identity = path.stat()
        self._scratch_identity = (identity.st_dev, identity.st_ino)
        return path

    @property
    def selector(self):
        return self.sdks["repo"][0]

    @property
    def sdk(self):
        return self.sdks["repo"][1]

    @property
    def lake(self):
        return self.sdk / "bin" / ("lake.exe" if os.name == "nt" else "lake")

    @cached_property
    def _construction(self):
        return prepare_construction_environment(self.work / "construction", self.source)

    @cached_property
    def _execution(self):
        return prepare_execution_environment(self.work / "execution", self.source)

    def env(self, phase, overrides=None):
        if phase == "construction":
            base = self._construction
        elif phase == "execution":
            base = self._execution
        else:
            raise ValueError(f"unknown test environment phase: {phase}")
        return apply_overrides(dict(base), overrides)

    def run(self, *command, phase="execution", overrides=None, timeout=None, quiet=False):
        env = self.env(phase, overrides)

        def observe(stdout, stderr):
            self.runner.skips.extend(_named_skips(stdout, stderr))

        first_skip = len(self.runner.skips)
        try:
            result = run_with_watchdog(
                command, cwd=self.repo, env=env, timeout=timeout, scratch=Path(env["TMPDIR"]), observe=observe
            )
        except subprocess.TimeoutExpired as error:
            _output(error.stdout, error.stderr)
            raise CommandFailed(f"{command[0]} exceeded {error.timeout:g}s") from error
        if result.returncode or not quiet:
            _output(result.stdout, result.stderr)
        else:
            for skip in self.runner.skips[first_skip:]:
                print(f"host skip {skip}", file=sys.stderr, flush=True)
        if result.returncode:
            raise CommandFailed(f"{' '.join(map(str, command))} exited {result.returncode}")
        return result

    def build(self, *targets):
        self.run(self.lake, "build", *targets, phase="construction", quiet=True)

    def lean_cases(self, selection):
        suffix = ".exe" if os.name == "nt" else ""
        self.run(
            self.repo / ".lake/build/bin" / f"beam-fast-test{suffix}",
            "--suite",
            selection,
            timeout={"pure": 30, "runtime": 60}[selection],
            overrides={"LEAN_ABORT_ON_PANIC": "1"},
        )

    def retain(self):
        self._retain = True

    def __enter__(self):
        return self

    def __exit__(self, *_):
        work = self.__dict__.get("work")
        if work is None:
            return
        if self._retain:
            print(f"retained {self.name} workspace with save-finalization evidence: {work}", file=sys.stderr)
            return
        try:
            info = work.lstat()
            if not stat.S_ISDIR(info.st_mode) or (info.st_dev, info.st_ino) != self._scratch_identity:
                raise OSError(f"refusing to clean replaced scratch directory {work}")
            shutil.rmtree(work)
        except OSError as error:
            self.runner.outcomes[f"{self.name}.cleanup"] = Outcome("failed", str(error))
