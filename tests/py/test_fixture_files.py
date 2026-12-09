# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import os
import subprocess

import pytest
from beam_test.fixture_files import sha256_file, write_placeholder_executable, write_stub_command

pytestmark = pytest.mark.unit

# The body's quotes and `$` must reach Python untouched, as must each argument.
ECHO = (
    "import json, sys\n"
    "print(json.dumps(sys.argv[1:]), end='\\n$HOME\\n')\n"
    "sys.stdout.write(sys.stdin.read())\n"
    "sys.exit(7)\n"
)


def test_a_stub_command_passes_arguments_streams_and_status_through(tmp_path):
    """*Catches* a launcher that splits, expands or re-quotes arguments, or drops the body's status."""
    stub = write_stub_command(tmp_path / "bin dir", "it's", ECHO)
    arguments = ["two words", "it's", 'say "α"', "$HOME", "*", ""]
    result = subprocess.run([stub, *arguments], input=b"piped\n", capture_output=True, timeout=30, check=False)
    assert (result.returncode, result.stderr) == (7, b""), result
    assert result.stdout.decode("utf-8").splitlines() == [
        '["two words", "it\'s", "say \\"\\u03b1\\"", "$HOME", "*", ""]',
        "$HOME",
        "piped",
    ]


def test_a_stub_command_ignores_ambient_python_configuration(tmp_path):
    stub = write_stub_command(tmp_path, "probe", "import sys\nprint(sys.flags.isolated)\n")
    env = dict(os.environ, PYTHONPATH=str(tmp_path / "foreign"), PYTHONSTARTUP=str(tmp_path / "startup.py"))
    result = subprocess.run([stub], env=env, capture_output=True, text=True, timeout=30, check=True)
    assert result.stdout == "1\n", result
    # A CRLF launcher written through newline translation would end its lines in `\r\r\n`.
    assert b"\r\r\n" not in stub.read_bytes()


def test_a_placeholder_is_an_empty_executable(tmp_path):
    placeholder = write_placeholder_executable(tmp_path / "runtime/bin/lean")
    assert placeholder.read_bytes() == b"" and os.access(placeholder, os.X_OK)
    assert sha256_file(placeholder) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
