# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""CLI process boundary (C1): what only a real `beam-cli` process shows.

These cases need the process environment (`BEAM_SESSION_ROOT`, `BEAM_DEBUG_TEXT`), the working
directory, an installation record, or a bound on a blocking read. Exit status, stream bytes, input
admission and dispatch order are owned in process by `cli.entry.*`; parsing by `cli.args.*`, session
decisions by `cli.daemon-control.*`, and signal disposition by `test_cli_signals.py`.
"""

import json
import os
import shutil
from pathlib import Path

import pytest
from beam_test.installation import frontend_member
from beam_test.json_wire import decode_json
from beam_test.scratch import link_or_copy

POSIX = pytest.mark.on("posix")


@pytest.fixture
def cli(products, spawn, execution_env, tmp_path):
    """Run the checkout `beam-cli` from an empty workspace that must never gain session state."""
    executable = products("beam-cli")
    workspace = tmp_path / "workspace"
    workspace.mkdir()
    env = dict(execution_env, BEAM_PROGRESS="0")

    def invoke(*args, executable=executable, input=None, timeout=15, cwd=workspace, env_overrides=None):
        return spawn.run(
            [executable, *map(str, args)],
            cwd=cwd,
            env=dict(env, **(env_overrides or {})),
            input=input.encode() if isinstance(input, str) else input,
            timeout=timeout,
        )

    invoke.workspace = workspace
    yield invoke
    assert not (workspace / ".beam").exists(), "a CLI failure created session state"


def failure(result, code, exit_code):
    """One JSON failure on stdout and exactly one `beam:` summary line on stderr."""
    assert result.returncode == exit_code, (result.stdout, result.stderr)
    response = decode_json(result.stdout.encode())
    assert response["ok"] is False and response["error"]["code"] == code, response
    assert "uncaught exception:" not in result.stderr
    assert sum(line.startswith(("beam:", "beam[")) for line in result.stderr.splitlines()) == 1, result.stderr
    return response["error"]


def test_version_reads_its_installation_record(installation, spawn, execution_env, tmp_path):
    """`--version` is a human command; a corrupt installation record is a human error."""
    copy = tmp_path / "installation"
    shutil.copytree(installation, copy, symlinks=True, copy_function=link_or_copy)

    def version():
        return spawn.run(
            [copy / frontend_member(installation, "cli"), "--version"], cwd=tmp_path, env=execution_env, timeout=15
        )

    result = version()
    assert result.returncode == 0 and result.stdout and result.stderr == "", result
    manifest = copy / "manifest.json"
    # Replace the file rather than mutating a hard-linked inode shared with the session's installation.
    manifest.unlink()
    manifest.write_text("invalid installation record")
    result = version()
    assert result.returncode == 1 and result.stdout == "" and result.stderr.startswith("beam: "), result


@POSIX
def test_a_fifo_named_input_is_refused_before_any_read(cli):
    """An unwritten FIFO would block a read; the 3 s bound catches a reader."""
    fifo = cli.workspace / "unwritten-input-fifo"
    os.mkfifo(fifo)
    for option, args in [
        ("--text-file", ("run-at", "Main.lean", "1", "1", "0", "--text-file", fifo)),
        ("--handle-file", ("run-with", "Main.lean", "--handle-file", fifo, "simp")),
    ]:
        error = failure(cli(*args, timeout=3), "invalidParams", 2)
        assert "requires a regular file" in error["message"], error
        assert error["data"]["argument"]["field"] == option, error


@pytest.fixture
def project(cli):
    """A Lean project inside the workspace, selected with `--root`."""
    root = cli.workspace / "project"
    root.mkdir()
    (root / "lakefile.toml").write_text('name = "x"\n')
    (root / "lean-toolchain").write_text("leanprover/lean4:v4.20.0\n")
    return root


def test_relative_session_root_is_refused_naming_the_variable(cli, project):
    result = cli("--root", project, "status", env_overrides={"BEAM_SESSION_ROOT": "relative-control-root"})
    error = failure(result, "invalidParams", 2)
    assert error["message"] == "BEAM_SESSION_ROOT must be an absolute path, got 'relative-control-root'"
    assert error["data"] == {
        "argument": {"field": "BEAM_SESSION_ROOT", "omitted_chars": 0, "preview": "relative-control-root"}
    }
    assert result.stderr.startswith(f"beam: {error['message']}\n"), result.stderr
    assert not (project / ".beam").exists() and not (cli.workspace / "relative-control-root").exists()


@POSIX
def test_symlinked_session_root_reports_its_canonical_session_dir_and_stays_empty(cli, project, tmp_path):
    base = tmp_path / "session base"
    base.mkdir()
    alias = tmp_path / "session alias"
    alias.symlink_to(base, target_is_directory=True)
    result = cli("--root", project, "status", env_overrides={"BEAM_SESSION_ROOT": alias})
    assert result.returncode == 0 and result.stderr == "", (result.stdout, result.stderr)
    status = decode_json(result.stdout.encode())["result"]
    assert status["state"] == "absent", status
    session_dir = Path(status["session_dir"])
    # One per-root leaf directly under the resolved base; the alias is never reported.
    assert session_dir.parent == base.resolve() and session_dir.name.isdecimal(), session_dir
    assert alias.is_symlink() and os.readlink(alias) == str(base)
    assert list(base.iterdir()) == [], "status created session state"
    assert not (project / ".beam").exists()


@POSIX
def test_status_at_the_filesystem_root_cannot_infer_a_project(cli, filesystem_root_discovery):
    root = Path("/")
    markers = [marker for marker in ("lean-toolchain", "lakefile.toml", "lakefile.lean") if (root / marker).exists()]
    if markers:
        reason = f"the filesystem root carries project markers {markers}, so root discovery succeeds there"
        filesystem_root_discovery(reason)
    result = cli("status", cwd=root)
    error = failure(result, "invalidParams", 2)
    assert error["message"] == "could not infer project root; use --root PATH"
    assert "result" not in decode_json(result.stdout.encode())
    assert result.stderr.startswith(f"beam: {error['message']}\n"), result.stderr


def test_confidential_feedback_cannot_disable_redaction(cli, project):
    report = {
        "title": "CLI feedback fixture",
        "kind": "bug",
        "severity": "medium",
        "summary": "Smoke report.",
        "reproduction": "lean-beam feedback-report --stdin",
        "expected": "A report card is returned.",
        "actual": "A report card is returned.",
        "request": {"source": "PRIVATE_CLI_CODE_57de"},
        "confidential": True,
    }
    result = cli("--root", project, "feedback-report", "--stdin", "--no-redact", input=json.dumps(report))
    error = failure(result, "invalidParams", 2)
    assert error["message"] == "invalid feedback input: 'confidential' cannot be combined with --no-redact"
    assert "PRIVATE_CLI_CODE_57de" not in result.stdout + result.stderr
    assert sorted(path.name for path in project.iterdir()) == ["lakefile.toml", "lean-toolchain"]


@pytest.mark.parametrize("source", ["stdin", "text-file"])
def test_debug_text_describes_the_probe_text_before_the_request_is_sent(cli, project, source):
    """`BEAM_DEBUG_TEXT` reports the exact text Beam will send, whichever source supplied it.

    `run-with` reports before it attaches, so no session is needed: the refusal that follows is
    the absent session, and the three debug lines come first on stderr.
    """
    text = 'é\\n x\n"q"'  # non-ASCII, a literal backslash-n, a real newline and a quote
    handle = '{"workspaceId":"w","epoch":0,"session":"s","raw":{}}'
    if source == "stdin":
        args, stdin, prefix, env = ("--stdin",), text, "beam:", {}
    else:
        text_file = project / "probe text.txt"
        text_file.write_bytes(text.encode())  # exact bytes: text mode writes CRLF on Windows
        args, stdin, prefix, env = ("--text-file", text_file), None, "beam[req-7]:", {"BEAM_REQUEST_ID": "req-7"}
        source = f"text-file:{text_file}"
    result = cli(
        "--root", project, "run-with", "Main.lean", handle, *args, input=stdin,
        env_overrides=dict(env, BEAM_DEBUG_TEXT="1"),
    )  # fmt: skip
    assert decode_json(result.stdout.encode())["error"]["code"] == "noLiveSession", result.stdout
    encoded = text.encode()
    assert result.stderr.splitlines()[:3] == [
        f"{prefix} debug text for run-with: source={source} utf8Bytes={len(encoded)} "
        "containsNewline=true containsLiteralBackslashN=true",
        f"{prefix} debug text escaped={json.dumps(text, ensure_ascii=False)}",
        f"{prefix} debug text utf8Hex={' '.join(f'{byte:02x}' for byte in encoded)}",
    ], result.stderr


def test_debug_text_is_silent_by_default(cli, project):
    result = cli("--root", project, "run-with", "Main.lean", '{"workspaceId":"w","epoch":0,"session":"s","raw":{}}',
                 "--stdin", input="exact trivial")  # fmt: skip
    assert "debug text" not in result.stderr, result.stderr
