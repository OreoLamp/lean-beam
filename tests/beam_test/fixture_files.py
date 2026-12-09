# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Files a fixture writes or copies: stub commands, hardlinks with explicit semantics, digests."""

import errno
import hashlib
import os
import shlex
import shutil
import sys
from pathlib import Path

from .host_skips import host_skip

_LINK_UNAVAILABLE = {errno.EXDEV, errno.EPERM, errno.EOPNOTSUPP, errno.ENOSYS, errno.EMLINK}


def _try_link(source, destination):
    try:
        os.link(source, destination)
    except OSError as error:
        if error.errno not in _LINK_UNAVAILABLE and getattr(error, "winerror", None) not in {1, 50, 1142, 1314}:
            raise
        return False
    return True


def link_or_copy(source, destination):
    if not _try_link(source, destination):
        shutil.copy2(source, destination)
    return destination


def link_for_test(source, destination, name):
    if _try_link(source, destination):
        return True
    host_skip(name, f"choose scratch with hardlink support for {source}")
    return False


def sha256_file(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def write_placeholder_executable(path):
    """An empty file with execute permission, for checks that admit executables but never run them."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b"")
    path.chmod(0o755)
    return path


def write_stub_command(directory, name, python_body):
    """Write a stand-in command `name` in `directory` that runs `python_body` with this Python.

    The body reads its arguments from `sys.argv[1:]`, and its exit status is the command's. It runs
    isolated from ambient Python configuration. On POSIX the command is `directory/name`, a
    `/bin/sh` launcher that holds the body; on Windows it is `directory/name.cmd`, with the body
    beside it in `name.py`. `cmd.exe` re-parses `%*`, so Windows arguments must not rely on
    embedded quotes or empty strings. Returns the command's path.
    """
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    if os.name == "nt":
        script = directory / f"{name}.py"
        script.write_text(python_body, encoding="utf-8")
        command = directory / f"{name}.cmd"
        command.write_text(f'@"{sys.executable}" -I "{script}" %*\r\n', encoding="utf-8", newline="")
        return command
    command = directory / name
    launcher = f'exec {shlex.quote(sys.executable)} -I -c {shlex.quote(python_body)} "$@"\n'
    command.write_text("#!/bin/sh\n" + launcher, encoding="utf-8")
    command.chmod(0o755)
    return command
