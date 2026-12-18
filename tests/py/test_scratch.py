# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Scratch helpers: stand-in commands, placeholders and link-or-copy."""

import errno
import os
import sys
import threading

import pytest
from beam_test.env import case_environment
from beam_test.scratch import (
    exclusive,
    link_or_copy,
    sha256_file,
    write_placeholder_executable,
    write_stand_in,
    write_stub_command,
)

# The body's quotes and `$` must reach Python untouched, as must each argument.
ECHO = (
    "import json, sys\n"
    "print(json.dumps(sys.argv[1:]), end='\\n$HOME\\n')\n"
    "sys.stdout.write(sys.stdin.read())\n"
    "sys.exit(7)\n"
)


ARGUMENTS = ["two words", "it's", 'say "α"', "$HOME", "*", ""]


def test_a_stub_command_passes_arguments_streams_and_status_through(tmp_path, spawn):
    """*Catches* a launcher that splits, expands or re-quotes arguments, or drops the body's status."""
    stub = write_stub_command(tmp_path / "bin dir", "it's", ECHO)
    result = spawn.run([stub, *ARGUMENTS], input=b"piped\n", env=case_environment(tmp_path / "env"), timeout=30)
    assert (result.returncode, result.stderr) == (7, ""), result
    assert result.stdout.splitlines() == [
        '["two words", "it\'s", "say \\"\\u03b1\\"", "$HOME", "*", ""]',
        "$HOME",
        "piped",
    ]


def test_a_stand_in_runs_its_recorded_command_with_its_own_arguments(tmp_path, spawn):
    """Windows stubs are stand-ins; this proves the mechanism on every OS. *Catches* a stand-in that
    drops or re-splits an argument, loses stdin, or reports its own status instead of the command's,
    or that is read-only, which Windows refuses to delete or replace."""
    body = tmp_path / "echo.py"
    body.write_text(ECHO, encoding="utf-8")
    stand_in = write_stand_in(tmp_path / "bin dir", "it's", [sys.executable, "-I", body, "recorded"])
    assert os.stat(stand_in).st_mode & 0o200, f"the stand-in is writable: {oct(os.stat(stand_in).st_mode)}"
    result = spawn.run([stand_in, *ARGUMENTS], input=b"piped\n", env=case_environment(tmp_path / "env"), timeout=30)
    assert (result.returncode, result.stderr) == (7, ""), result
    assert result.stdout.splitlines() == [
        '["recorded", "two words", "it\'s", "say \\"\\u03b1\\"", "$HOME", "*", ""]',
        "$HOME",
        "piped",
    ]


def test_a_stub_command_ignores_ambient_python_configuration(tmp_path, spawn):
    stub = write_stub_command(tmp_path, "probe", "import sys\nprint(sys.flags.isolated)\n")
    env = case_environment(tmp_path / "env", {"PYTHONPATH": tmp_path / "foreign", "PYTHONSTARTUP": tmp_path / "s.py"})
    result = spawn.run([stub], env=env, timeout=30)
    assert (result.returncode, result.stdout) == (0, "1\n"), result


def test_a_placeholder_is_an_empty_executable(tmp_path):
    placeholder = write_placeholder_executable(tmp_path / "runtime/bin/lean")
    assert placeholder.read_bytes() == b"" and os.access(placeholder, os.X_OK)
    assert sha256_file(placeholder) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"


@pytest.mark.parametrize("reason", [errno.EXDEV, errno.EOPNOTSUPP])
def test_fixture_copy_falls_back_when_links_are_unavailable(tmp_path, monkeypatch, reason):
    source, destination = tmp_path / "source", tmp_path / "destination"
    source.write_bytes(b"fixture payload")

    def unavailable(*_):
        raise OSError(reason, os.strerror(reason))

    monkeypatch.setattr(os, "link", unavailable)
    link_or_copy(source, destination)
    assert destination.read_bytes() == b"fixture payload"
    assert not destination.samefile(source)


def test_a_lock_held_elsewhere_is_announced_once_then_awaited(tmp_path):
    """*Catches* a run that waits on another run's lock without saying so, or that takes the lock
    while it is still held."""
    lock, announced, taken = tmp_path / "lock", threading.Event(), threading.Event()

    def contend():
        with exclusive(lock, announced.set):
            taken.set()

    with exclusive(lock, lambda: pytest.fail("an uncontended lock announced a wait")):
        contender = threading.Thread(target=contend)
        contender.start()
        assert announced.wait(10), "the waiting holder said nothing"
        assert not taken.wait(0.2), "the lock was taken while held"
    contender.join(10)
    assert taken.is_set()
