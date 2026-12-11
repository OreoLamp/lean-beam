# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""Doctor process boundary: streams and exit status for project (C4) and client (C3) doctor.

Report contents are owned by `beam-fast-test --filter cli.daemon-control.project-doctor-report`
and `--filter cli.client-doctor`; option parsing by `cli.client-doctor.options`; report-write
failure evidence by `cli.presentation.client-report-output`.
"""

import json
import os
import stat
from types import SimpleNamespace

import pytest
from beam_test.installation import frontend_member
from beam_test.json_wire import decode_json, decode_matching_json
from beam_test.scratch import sha256_file, write_stub_command

# Project doctor


@pytest.fixture
def project_doctor(installation, execution_env, tmp_path, spawn):
    """A project whose toolchain is unavailable, with an `elan` that records any invocation."""
    project = tmp_path / "project"
    project.mkdir()
    (project / "lean-toolchain").write_text("missing-doctor-compiler\n")
    fake_bin = tmp_path / "bin"
    elan = (
        "import os, sys\n"
        "with open(os.environ['BEAM_TEST_ELAN_LOG'], 'a') as log:\n    log.write(' '.join(sys.argv[1:]) + '\\n')\n"
        "sys.exit(1)\n"
    )
    write_stub_command(fake_bin, "elan", elan)
    log = tmp_path / "elan.log"
    env = dict(
        execution_env,
        ELAN_HOME=str(tmp_path / "elan"),
        PATH=str(fake_bin) + os.pathsep + execution_env["PATH"],
        BEAM_TEST_ELAN_LOG=str(log),
    )

    def run(*args):
        return spawn.run(
            [installation / frontend_member(installation, "cli"), *args], env=env, cwd=tmp_path, timeout=15
        )

    run.project = project
    yield run
    assert not log.exists(), "doctor invoked elan"
    assert not (project / ".beam").exists(), "doctor created session state"


def test_project_doctor_failure_is_one_text_report(project_doctor):
    result = project_doctor("--root", project_doctor.project, "doctor")
    assert result.returncode == 1 and result.stdout == "", result
    assert result.stderr.count("unavailable locally") == 1, result.stderr
    assert "daemon status: absent" in result.stderr and "daemon incidents: none" in result.stderr
    assert '"ok"' not in result.stderr


@pytest.mark.parametrize("pretty", [False, True], ids=["compact", "pretty"])
def test_project_doctor_argument_errors_follow_the_selected_format(project_doctor, pretty):
    selectors = ["--pretty"] if pretty else []
    text = project_doctor(*selectors, "--root", project_doctor.project, "doctor", "--unknown")
    assert text.returncode == 2 and text.stdout == "", text
    assert "doctor [--json]" in text.stderr
    for args in [
        ("--root", project_doctor.project, "doctor", "--unknown", "--json"),
        ("--root", project_doctor.project / "missing", "doctor", "--json"),
    ]:
        result = project_doctor(*selectors, *args)
        assert result.returncode == 2 and result.stderr == "", result
        assert decode_json(result.stdout.encode())["error"]["code"] == "invalidParams"
        assert (result.stdout.count("\n") > 1) == pretty, result.stdout
    missing = project_doctor(*selectors, "--root", project_doctor.project / "missing", "doctor")
    assert missing.returncode == 2 and missing.stdout == "", missing
    assert missing.stderr.startswith("beam: ") and "workspace root does not exist" in missing.stderr, missing


@pytest.mark.parametrize("stream", ["stdout-fails", "stdout-flush-fails"])
@pytest.mark.parametrize("mode", ["text", "json"])
def test_failed_report_output_never_appends_json(products, spawn, execution_env, tmp_path, mode, stream):
    """A report whose write or flush failed is attempted once and never followed by a JSON error."""
    command = [products("beam-cli-fixture"), "--doctor-report-output", mode, stream]
    result = spawn.run(command, cwd=tmp_path, env=execution_env, timeout=15)
    assert result.returncode == 1, result
    assert "fixture response write attempts: 1" in result.stderr
    if mode == "json" and stream == "stdout-flush-fails":
        assert decode_json(result.stdout.encode())["ok"] is True
    else:
        assert '"ok":false' not in result.stdout and '"ok": false' not in result.stdout, result.stdout


# Client doctor


@pytest.fixture
def client_doctor(products, spawn, execution_env, tmp_path):
    """Inspect real files under an isolated home; inspection writes nothing and runs nothing."""
    cli = products("beam-cli")
    home, workspace = tmp_path / "env/home", tmp_path / "workspace"
    (workspace / ".git").mkdir(parents=True)
    marker = tmp_path / "unexpected-execution"
    sentinel = f"import pathlib, sys\npathlib.Path({str(marker)!r}).touch()\nsys.exit(99)\n"
    sentinels = tmp_path / "client-sentinels"
    launchers = {
        name: write_stub_command(sentinels, name, sentinel)
        for name in ["codex", "claude", "pi", "opencode", "vibe", "agy", "lean", "lake", "elan", "lean-beam-mcp"]
    }
    env = dict(execution_env, PATH=str(sentinels) + os.pathsep + execution_env["PATH"])

    def snapshot():
        result = {}
        for path in sorted(tmp_path.rglob("*")):
            info = path.lstat()
            content = None
            if stat.S_ISLNK(info.st_mode):
                content = os.readlink(path)
            elif stat.S_ISREG(info.st_mode):
                content = sha256_file(path)
            # Reads may update atime; creation, modification, permissions and content must not change.
            result[str(path.relative_to(tmp_path))] = (info.st_mode, info.st_mtime_ns, content)
        return result

    def run(*args, expected, global_args=(), cwd=workspace):
        before = snapshot()
        output = {}

        def observe(out, err):
            output.update(stdout=out.buffer.read(), stderr=err.buffer.read())

        command = [cli, *global_args, "doctor", "clients", *args]
        result = spawn.run(command, cwd=cwd, env=env, timeout=15, observe=observe)
        # Exact bytes: the formats' line structure is part of the contract.
        result = SimpleNamespace(returncode=result.returncode, **output)
        assert result.returncode == expected, (result.stdout, result.stderr)
        assert snapshot() == before, "client doctor changed inspected files or created state"
        assert not marker.exists(), "client doctor launched a configured executable"
        return result

    def configure(text):
        path = home / ".codex/config.toml"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    run.configure, run.home, run.workspace, run.launcher = configure, home, workspace, launchers["lean-beam-mcp"]
    return run


def compare_formats(client_doctor, args, expected):
    compact = client_doctor(*args, expected=expected)
    pretty = client_doctor(*args, expected=expected, global_args=("--pretty",))
    assert compact.stderr == pretty.stderr == b""
    assert compact.stdout.count(b"\n") == 1, compact.stdout
    assert pretty.stdout.count(b"\n") > 1, pretty.stdout
    return decode_matching_json(compact.stdout, pretty.stdout)


@pytest.mark.parametrize(
    ("config", "severity"),
    [(None, 0), ("malformed = [", 1), ("[mcp_servers.lean-beam]\ncommand = 'custom-launcher'\n", 2)],
    ids=["ok", "error", "reminder"],
)
def test_client_doctor_exits_by_severity_in_both_formats(client_doctor, config, severity):
    if config is not None:
        client_doctor.configure(config)
    report = compare_formats(client_doctor, ("codex", "--json"), severity)
    assert report["kind"] == "clientInspection" and "ok" not in report, report


def test_client_doctor_text_report_goes_to_stdout(client_doctor):
    client_doctor.configure(f"[mcp_servers.'lean-beam']\ncommand = {json.dumps(str(client_doctor.launcher))}\n")
    result = client_doctor("codex", expected=0)
    assert result.stderr == b"" and result.stdout.startswith(b"Beam client configuration\n\ncodex: "), result.stdout
    assert b'"kind"' not in result.stdout


def test_client_doctor_explicit_root_needs_no_lean_project(client_doctor, tmp_path):
    result = client_doctor("codex", "--json", expected=0, global_args=("--root", client_doctor.workspace), cwd=tmp_path)
    assert decode_json(result.stdout)["workspace"] == str(client_doctor.workspace)


@pytest.mark.parametrize(
    "args",
    [("unknown-client",), ("pi", "codex"), ("codex", "--config"), ("codex", "--json", "--verbose")],
    ids=lambda args: " ".join(args),
)
def test_client_doctor_usage_errors_are_diagnostic_and_format_aware(client_doctor, args):
    """Text usage goes to stderr once; JSON usage is one invalidParams response without a report."""
    if "--json" not in args:
        text = client_doctor(*args, expected=2)
        assert text.stdout == b"" and text.stderr.count(b"usage: lean-beam") == 1, text.stderr
        args = (*args, "--json")
    failure = compare_formats(client_doctor, args, 2)
    assert failure["ok"] is False and failure["error"]["code"] == "invalidParams", failure
    assert "kind" not in failure and "usage:" not in failure["error"]["message"], failure
