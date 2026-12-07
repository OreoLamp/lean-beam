# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""CLI process boundary (C1): exit status, stream bytes, input admission and dispatch ordering.

Parsing and lowering are owned by `beam-fast-test --filter cli.args`, session decisions and
descriptor remedies by `cli.daemon-control`, and signal disposition by `test_cli_signals.py`.
"""

import os
import shlex
import subprocess
from pathlib import Path

import pytest
from beam_test.installation_fixture import stage
from beam_test.json_wire import decode_json, decode_matching_json

pytestmark = pytest.mark.component

POSIX = pytest.mark.skipif(os.name == "nt", reason="POSIX file and shell fixture")


@pytest.fixture
def cli(checkout_binary, execution_env, tmp_path):
    """Run the checkout `beam-cli` from an empty workspace that must never gain session state."""
    executable = checkout_binary("beam-cli")
    workspace = tmp_path / "workspace"
    workspace.mkdir()
    env = dict(execution_env, BEAM_PROGRESS="0")

    def invoke(*args, executable=executable, input=None, timeout=15):
        return subprocess.run(
            [executable, *map(str, args)],
            cwd=workspace,
            env=env,
            input=input,
            capture_output=True,
            text=True,
            timeout=timeout,
        )

    invoke.workspace = workspace
    yield invoke
    assert not (workspace / ".beam").exists(), "a CLI failure created session state"


def _public_keys(value, path=()):
    """Public error data is snake_case and never carries a projection fallback."""
    if isinstance(value, dict):
        for key, item in value.items():
            assert key != "projection_error" and key == key.lower(), (path, key)
            if key in {"original_data", "observed_response", "operation_response", "helper_error"}:
                continue
            if path == ("operation_outcome",) and key == "error":
                continue
            _public_keys(item, (*path, key))
    elif isinstance(value, list):
        for item in value:
            _public_keys(item, path)


def failure(result, code, exit_code):
    """One JSON failure on stdout and exactly one `beam:` summary line on stderr."""
    assert result.returncode == exit_code, (result.stdout, result.stderr)
    response = decode_json(result.stdout.encode())
    assert response["ok"] is False and response["error"]["code"] == code, response
    _public_keys(response["error"].get("data"))
    assert "uncaught exception:" not in result.stderr
    assert sum(line.startswith(("beam:", "beam[")) for line in result.stderr.splitlines()) == 1, result.stderr
    return response["error"]


def human_error(result, exit_code=2):
    assert result.returncode == exit_code, (result.stdout, result.stderr)
    assert result.stdout == ""
    assert result.stderr.startswith("beam: "), result.stderr


def test_help_is_human_output(cli):
    for args in [("-h",), ("--help",), ("help",)]:
        result = cli(*args)
        assert result.returncode == 0 and result.stderr == "", result.stderr
        assert result.stdout.startswith("usage:\n  lean-beam --version\n"), result.stdout


@pytest.mark.parametrize(
    "args",
    [("prune", "--unknown"), ("-h", "--unknown"), ("help", "--unknown"), ("version", "--unknown")],
    ids=lambda args: " ".join(args),
)
def test_human_command_errors_emit_no_json(cli, args):
    human_error(cli(*args))


@pytest.mark.parametrize("command", ["-h", "--help", "--version"])
def test_human_commands_report_root_failures_without_json(cli, command):
    missing = cli.workspace / "missing"
    result = cli("--root", missing, command)
    human_error(result)
    assert result.stderr == f"beam: workspace root does not exist: {missing}\n"


def test_version_reads_its_installation_record(execution_env, repo_sdk, tmp_path, pytestconfig):
    """`--version` is a human command; a corrupt installation record is a human error."""
    installation = tmp_path / "installation"
    selector = (pytestconfig.rootpath / "lean-toolchain").read_text(encoding="utf-8").strip()
    stage(installation, repo=pytestconfig.rootpath, admitted=(selector, repo_sdk))

    def version():
        return subprocess.run(
            [installation / "libexec/beam-cli", "--version"],
            cwd=tmp_path,
            env=execution_env,
            capture_output=True,
            text=True,
            timeout=15,
        )

    result = version()
    assert result.returncode == 0 and result.stdout and result.stderr == "", result
    (installation / "manifest.json").write_text("invalid installation record")
    human_error(version(), exit_code=1)


@pytest.mark.parametrize("command", ["status", "sync"])
def test_json_is_compact_by_default_and_pretty_on_request(cli, command):
    """The same response in both formats, in the same key order; `sync` without a file is an error."""
    compact = cli("--root", cli.workspace, command)
    pretty = cli("--pretty", "--root", cli.workspace, command)
    expected = 0 if command == "status" else 2
    assert compact.returncode == pretty.returncode == expected, (compact.stderr, pretty.stderr)
    assert compact.stdout.count("\n") == 1, compact.stdout
    assert pretty.stdout.count("\n") > 1, pretty.stdout
    value = decode_matching_json(compact.stdout.encode(), pretty.stdout.encode())
    if command == "sync":
        failure(compact, "invalidParams", 2)
        assert value["error"]["code"] == "invalidParams"


@pytest.mark.parametrize(
    ("args", "detail"),
    [
        ((), "a command is required"),
        (("synk",), "synk"),
        (("sync",), "sync"),
        (("hover", "Main.lean"), "hover"),
        (("--root",), "--root"),
        (("--session-dir",), "--session-dir"),
        (("recover", "--wrong"), "--wrong"),
        (("feedback-report", "--input"), "--input"),
        (("feedback-report", "--unknown"), "--unknown"),
    ],
    ids=lambda value: " ".join(value) if isinstance(value, tuple) else None,
)
def test_usage_is_short_and_names_the_command(cli, args, detail):
    result = cli(*args)
    assert detail in failure(result, "invalidParams", 2)["message"]
    assert len(result.stderr) < 600, result.stderr


@pytest.mark.parametrize(
    ("args", "detail"),
    [
        (("hover", "Main.lean", "1", "-1", "0"), "-1"),
        (("hover", "Main.lean", "1", "0", "0"), "1-based positive integer"),
        (("run-at", "Main.lean", "one", "1", "0", "#check 1"), "one"),
        (("run-at", "Main.lean", "1", "0", "0", "#check 1"), "1-based positive integer"),
        (("todo", "Main.lean", "1", "0", "0", "1", "0"), "1-based positive integer"),
        (("todo", "Main.lean", "1", "1", "0", "2", "0", "--kind", "alien"), "alien"),
        (("goals", "unknown", "Main.lean", "1", "1", "0"), "unknown"),
        (("run-at", "Main.lean", "invalid-version", "0", "0", "--", "doctor", "--json"), "invalid-version"),
    ],
    ids=lambda value: " ".join(value) if isinstance(value, tuple) else None,
)
def test_argument_errors_precede_project_selection(cli, args, detail):
    """Dispatch parses before it selects a project: the workspace has no Lean project or session."""
    result = cli(*args)
    assert detail in failure(result, "invalidParams", 2)["message"]
    assert "usage:" in result.stderr


def test_missing_root_is_one_line(cli):
    missing = cli.workspace / "missing-workspace"
    result = cli("--root", missing, "status")
    error = failure(result, "invalidParams", 2)
    assert error["message"] == f"workspace root does not exist: {missing}"
    assert result.stderr == f"beam: {error['message']}\n"


def named_input_commands(path):
    return [
        ("--text-file", ("run-at", "Main.lean", "1", "1", "0", "--text-file", path)),
        ("--handle-file", ("run-with", "Main.lean", "--handle-file", path, "simp")),
    ]


def named_input(cli, path, detail):
    for option, args in named_input_commands(path):
        error = failure(cli(*args, timeout=3), "invalidParams", 2)
        assert detail in error["message"], error
        assert error["data"]["argument"]["field"] == option, error


def test_named_input_directory_is_refused(cli):
    named_input(cli, cli.workspace, "requires a regular file")


def test_named_input_missing_file_names_option_and_path(cli):
    missing = cli.workspace / "missing-named-input"
    for option, args in named_input_commands(missing):
        error = failure(cli(*args), "invalidParams", 2)
        assert error["message"].startswith(f"cannot read {option} '{missing}': no such file"), error
        assert error["data"]["argument"]["field"] == option, error


@POSIX
def test_named_input_unreadable_file_is_refused(cli):
    if os.geteuid() == 0:
        pytest.skip("root reads files without permission bits")
    target = cli.workspace / "unreadable-named-input"
    target.write_text("{}")
    target.chmod(0)
    try:
        named_input(cli, target, "cannot read")
    finally:
        target.chmod(0o600)


@POSIX
@pytest.mark.parametrize("kind", ["fifo", "device"])
def test_special_files_are_refused_before_any_read(cli, kind):
    """An unwritten FIFO would block a read; the 3 s bound catches a reader."""
    if kind == "fifo":
        path = cli.workspace / "unwritten-input-fifo"
        os.mkfifo(path)
    else:
        path = Path("/dev/null")
    named_input(cli, path, "requires a regular file")


@POSIX
def test_named_input_loop_is_refused_and_regular_symlink_admitted(cli):
    loop = cli.workspace / "input-loop"
    loop.symlink_to(loop)
    named_input(cli, loop, "cannot resolve")
    target = cli.workspace / "regular-input"
    target.write_text("{}")
    link = cli.workspace / "regular-input-link"
    link.symlink_to(target)
    (text, text_args), (_, handle_args) = named_input_commands(link)
    # Admitted inputs reach the next check: project selection, then handle decoding.
    assert "Lean" in failure(cli("--root", cli.workspace, *text_args), "invalidParams", 2)["message"]
    assert "invalid handle payload" in failure(cli(*handle_args), "invalidParams", 2)["message"]


def test_stdin_and_dash_handle_stream(cli):
    text = cli("--root", cli.workspace, "run-at", "Main.lean", "1", "1", "0", "--stdin", input="#check Nat")
    assert "Lean" in failure(text, "invalidParams", 2)["message"]
    handle = cli("run-with", "Main.lean", "-", "simp", input="{}")
    assert "invalid handle payload" in failure(handle, "invalidParams", 2)["message"]


def test_invalid_inline_handle_has_one_usage_response(cli):
    assert "handle" in failure(cli("run-with", "Main.lean", "{invalid", "simp"), "invalidParams", 2)["message"]


def test_argument_control_characters_are_escaped_on_stderr(cli):
    result = cli("hover", "Main.lean", "Ω-bad\n\r\t\x1b[31m\x7f\u0085", "0", "0")
    failure(result, "invalidParams", 2)
    assert not any(control in result.stderr for control in ("\r", "\t", "\x1b", "\x7f", "\u0085")), result.stderr
    assert r"\u001b" in result.stderr
    assert len(result.stderr.splitlines()) == 2, result.stderr


def test_no_live_owner_has_its_own_exit_and_copyable_remedy(cli):
    result = cli("--root", cli.workspace, "stats")
    command = failure(result, "noLiveSession", 3)["data"]["remedy_command"]
    assert command == {
        "executable": "lean-beam",
        "arguments": ["--root", str(cli.workspace), "--session-dir", str(cli.workspace / ".beam"), "serve"],
    }
    assert shlex.split(result.stderr.splitlines()[-1]) == [command["executable"], *command["arguments"]]


@POSIX
def test_control_bearing_remedy_is_exact_in_json_and_escaped_on_stderr(cli):
    project = cli.workspace / "project Ω 'space\nwith-escape\x1b[31m"
    project.mkdir()
    result = cli("--root", project, "stats")
    command = failure(result, "noLiveSession", 3)["data"]["remedy_command"]
    assert command["arguments"] == ["--root", str(project), "--session-dir", str(project / ".beam"), "serve"]
    lines = result.stderr.splitlines()
    assert len(lines) == 2 and "\x1b" not in result.stderr, result.stderr
    assert "remedy (escaped display; exact command in error.data.remedy_command)" in result.stderr
    assert r"\n" in lines[1] and r"\u001b" in lines[1], lines[1]
    assert not (project / ".beam").exists()


@pytest.mark.parametrize(
    ("args", "code", "exit_code", "message"),
    [
        (("internal",), "internalError", 1, "fixture unexpected fault"),
        (("input-io", "missing"), "invalidParams", 2, None),
        (("input-io", "permission"), "invalidParams", 2, None),
        (("input-io", "eio"), "internalError", 1, None),
        (("input-io", "resources"), "internalError", 1, None),
    ],
    ids=lambda value: " ".join(value) if isinstance(value, tuple) else None,
)
def test_failures_map_to_exit_status_and_one_response(cli, checkout_binary, args, code, exit_code, message):
    """`Cli.run` keeps unexpected faults internal and classifies input-file faults by kind."""
    result = cli("--cli-error", *args, executable=checkout_binary("beam-cli-fixture"))
    error = failure(result, code, exit_code)
    if message is not None:
        assert error["message"] == message
    else:
        assert "--text-file" in error["message"] and "fixture-input" in error["message"], error


def test_broker_failure_code_and_data_survive(cli, checkout_binary):
    result = cli("--cli-error", "broker", executable=checkout_binary("beam-cli-fixture"))
    assert failure(result, "fileChanged", 1)["data"] == {"original_data": {"version": 7}}
    response = decode_json(result.stdout.encode())
    assert response["client_request_id"] == "fixture-request"
    assert response["error"]["document_progress"] == {"updates": 9, "done": False}


def test_semantic_failure_is_a_completed_response(cli, checkout_binary):
    result = cli("--cli-error", "semantic", executable=checkout_binary("beam-cli-fixture"))
    assert result.returncode == 0, result.stderr
    assert result.stdout == '{"ok":true,"result":{"success":false}}\n'
