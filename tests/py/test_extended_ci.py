# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check extended-CI destination guards and exact-revision run selection offline."""

import importlib.util
import json
import subprocess
import sys
from pathlib import Path
from unittest.mock import patch

import pytest

pytestmark = pytest.mark.unit

_spec = importlib.util.spec_from_file_location(
    "extended_ci", Path(__file__).resolve().parents[2] / "scripts/extended-ci.py"
)
ci = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ci)
SHA = "a" * 40
FORK = ci.DEFAULT_FORK
BRANCH = f"extended-ci/{SHA}"
PUSH = ("git", "push", f"git@github.com:{FORK}.git", f"{SHA}:refs/heads/{BRANCH}")


class FakeGitHub:
    """Answer the helper's git and gh commands from in-memory state, recording every call."""

    def __init__(self):
        self.calls = []
        self.dirty = ""
        self.metadata = {"full_name": FORK, "fork": True, "parent": {"full_name": ci.UPSTREAM}}
        self.variable = "true"
        self.workflow_state = "active"
        self.remote_sha = ""
        self.runs = []

    def command(self, *args, capture=True):
        self.calls.append(args)
        if args[:3] == ("git", "status", "--porcelain"):
            return self.dirty
        if args[:2] == ("git", "rev-parse"):
            return SHA
        if args[:2] == ("gh", "api"):
            if args[2].endswith("/BEAM_FULL_MACOS_CI"):
                return json.dumps({"value": self.variable})
            if args[2].endswith("/ci.yml"):
                return json.dumps({"state": self.workflow_state})
            return json.dumps(self.metadata)
        if args[:2] == ("git", "ls-remote"):
            return f"{self.remote_sha}\trefs/heads/{BRANCH}" if self.remote_sha else ""
        if args[:3] == ("gh", "run", "list"):
            return json.dumps(self.runs)
        if args == ("gh", "workflow", "run", "ci.yml", "--repo", FORK, "--ref", BRANCH):
            self.runs = [{"databaseId": 42, "headSha": SHA, "url": "https://example.test/run/42"}]
            return ""
        if args == PUSH:
            return ""
        raise AssertionError(f"unexpected external command: {args}")

    def submit(self, **kwargs):
        with patch.object(ci, "run", side_effect=self.command), patch.object(ci.time, "sleep"), patch("builtins.print"):
            return ci.submit(FORK, **kwargs)

    def wrote(self):
        return any(call[:2] == ("git", "push") or call[:3] == ("gh", "workflow", "run") for call in self.calls)


@pytest.fixture
def github():
    return FakeGitHub()


def _redirect(github):
    github.metadata["full_name"] = ci.UPSTREAM


def _unrelated(github):
    github.metadata["parent"]["full_name"] = "elsewhere/project"


@pytest.mark.parametrize(
    ("arrange", "message"),
    [
        pytest.param(_redirect, "redirects", id="redirect-to-upstream"),
        pytest.param(_unrelated, "network", id="unrelated-fork"),
        pytest.param(lambda github: github.metadata.update(fork=False), "upstream", id="not-a-fork"),
        pytest.param(lambda github: setattr(github, "variable", "false"), "BEAM_FULL_MACOS_CI", id="combined-mode"),
        pytest.param(lambda github: setattr(github, "dirty", " M tracked\n?? new-file"), "local edits", id="dirty"),
        pytest.param(
            lambda github: setattr(github, "workflow_state", "disabled_fork"), "enable ci.yml", id="disabled-workflow"
        ),
        pytest.param(lambda github: setattr(github, "remote_sha", "b" * 40), "another commit", id="conflicting-branch"),
    ],
)
def test_unsafe_destination_is_rejected_before_push_or_dispatch(github, arrange, message):
    arrange(github)
    with pytest.raises(ValueError, match=message):
        github.submit()
    assert not github.wrote()


def test_upstream_metadata_is_never_a_fork():
    with pytest.raises(ValueError, match="upstream"):
        ci.verify_fork(ci.UPSTREAM, {"full_name": ci.UPSTREAM, "fork": False})


def test_stale_run_cannot_satisfy_current_revision(github):
    github.runs = [{"databaseId": 1, "headSha": "b" * 40, "url": "stale"}]
    assert github.submit()["databaseId"] == 42
    assert PUSH in github.calls


def test_existing_exact_revision_run_is_reused(github):
    github.runs = [{"databaseId": 7, "headSha": SHA, "url": "existing"}]
    assert github.submit()["databaseId"] == 7
    assert not any(call[:3] == ("gh", "workflow", "run") for call in github.calls)


def test_wait_streams_and_propagates_ci_failure(github):
    def watch(*args, capture=True):
        if args[:3] == ("gh", "run", "watch"):
            assert not capture, "watch output must stream to the terminal"
            raise subprocess.CalledProcessError(1, args, stderr="CI failed")
        return github.command(*args)

    with (
        patch.object(ci, "run", side_effect=watch),
        patch.object(ci.time, "sleep"),
        patch("builtins.print"),
        pytest.raises(subprocess.CalledProcessError),
    ):
        ci.submit(FORK, wait=True)


def test_uncaptured_command_streams_output_and_preserves_exit_status(capfd):
    # A real child: a captured watcher used to hide its output and lose stdout-only diagnostics.
    child = "print('watch progress', flush=True); raise SystemExit(7)"
    with pytest.raises(subprocess.CalledProcessError) as raised:
        ci.run(sys.executable, "-c", child, capture=False)
    assert raised.value.returncode == 7
    assert capfd.readouterr().out == "watch progress\n"


@pytest.mark.parametrize(
    ("error", "diagnostic"),
    [
        pytest.param(
            subprocess.CalledProcessError(1, ["gh"], output="workflow dispatch failed", stderr=""),
            "workflow dispatch failed",
            id="stdout-only-error",
        ),
        pytest.param(FileNotFoundError("gh is not installed"), "gh is not installed", id="missing-command"),
        pytest.param(subprocess.CalledProcessError(7, ["gh"]), None, id="uncaptured-failure"),
    ],
)
def test_cli_reports_failures(capsys, error, diagnostic):
    with patch.object(ci, "submit", side_effect=error), patch.object(sys, "argv", ["extended-ci"]):
        assert ci.main() == 1
    stderr = capsys.readouterr().err
    if diagnostic is None:
        assert stderr.strip().removeprefix("extended-ci:").strip()
    else:
        assert diagnostic in stderr
