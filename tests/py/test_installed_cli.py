# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The installed CLI works and reports its own installation; a public feedback report reads the live daemon (C7, C14).

`--version` is the simplest check that an installation works at all, so it stays installed even
though its rendering is shared. Not owned here: help text and usage errors (`cli.args` and
component `test_cli_process.py`); feedback input errors, rendering and redaction
(`broker.feedback.*`); confidential reports, which never contact the daemon
(`collectConfidential`).
"""

import json
import re

import pytest
from beam_test.json_wire import decode_json
from beam_test.process_watchdog import run_json_command, run_with_watchdog
from beam_test.project_version import read_project_version
from beam_test.test_env import prepare_execution_environment

pytestmark = pytest.mark.integration


@pytest.fixture
def selector(pytestconfig):
    return (pytestconfig.rootpath / "lean-toolchain").read_text(encoding="utf-8").strip()


def test_version_reports_the_installations_own_identity(installed_runtime, tmp_path, pytestconfig):
    root = installed_runtime.root
    manifest = decode_json((root / "manifest.json").read_bytes())
    assert re.fullmatch(r"[0-9a-f]{64}", manifest["payloadHash"]), manifest
    assert re.fullmatch(r"[0-9a-f]{40}", manifest["sourceCommit"]), manifest
    wrapper = root / "bin/lean-beam"
    env = prepare_execution_environment(tmp_path)
    result = run_with_watchdog([wrapper, "--version"], cwd=tmp_path, env=env, timeout=30, scratch=env["TMPDIR"])
    assert (result.returncode, result.stderr) == (0, ""), result
    title, *lines = result.stdout.splitlines()
    assert title == f"lean-beam {read_project_version(pytestconfig.rootpath)}", result.stdout
    expected = {
        "wrapper": str(wrapper),
        "beam cli": str(root / manifest["components"]["frontends"]["cli"]),
        "runtime payload": manifest["payloadHash"],
        "source commit": manifest["sourceCommit"],
    }
    for label, value in expected.items():
        assert [line for line in lines if line.startswith(f"{label}:")] == [f"{label}: {value}"], result.stdout
    assert not any(line.startswith(("source branch:", "source dirty:")) for line in lines), result.stdout


def test_a_public_feedback_report_collects_the_live_daemon(installed_runtime, tmp_path, selector):
    case = installed_runtime.project(tmp_path, toolchain=selector)
    case.write({"lean-toolchain": selector + "\n", "lakefile.toml": 'name = "feedback"\n'})
    report = tmp_path / "report.json"
    fields = ("summary", "reproduction", "expected", "actual")
    report.write_text(json.dumps({"title": "Installed feedback", **dict.fromkeys(fields, "Observed.")}))
    command = [case.wrapper, "--root", case.root, "--session-dir", case.session_dir, "feedback-report"]
    with case.owner() as owner:
        result, public = run_json_command(
            [*command, "--input", report], cwd=case.root, env=case.env, timeout=60, scratch=case.env["TMPDIR"]
        )
    assert result.returncode == 0, result
    daemon = public["collected"]["daemon"]
    assert daemon["registryReadStatus"] == "current", daemon
    assert daemon["registry"]["daemonId"] == owner.receipt["generation"], (daemon, owner.receipt)
    # Without a live daemon the report still succeeds, with a warning that stats were not collected.
    assert public["collection_warnings"] == [], public
