# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Scratch the harness owns, and files a fixture writes or copies there.

The scratch root is explicit: `beam-test` validates the developer's `BEAM_TEST_TMP_ROOT` (or the
platform default) once and passes it on. Fixtures write stub commands, links and digests here.
"""

import contextlib
import errno
import hashlib
import os
import shlex
import shutil
import stat
import sys
import tempfile
from pathlib import Path

from . import REPO_ROOT
from .env import SCRATCH_ROOT, host, setting
from .sdk import exe

# `beam-test` builds the peer for every selection (`runner.PEER_TARGET`).
_PEER = REPO_ROOT / ".lake/build/bin" / exe("beam-test-peer")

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


def separate_from_lake_cache(directory):
    """On macOS, give each executable in a build's `bin` that Lake hard-linked to its artifact cache a
    file of its own; call it before starting one. macOS may start such a file under its name in the
    cache, where `@loader_path/../lib/lean` does not exist. A rename replaces the link, so the cached
    file is untouched; Lake trusts the copy's recorded hash."""
    if sys.platform != "darwin":
        return
    for path in Path(directory).iterdir():
        if path.stat().st_nlink > 1:
            copy = path.with_name(f"{path.name}.separate")
            copy.unlink(missing_ok=True)  # an interrupted run's, read-only like its source
            shutil.copy2(path, copy)
            copy.replace(path)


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
    `/bin/sh` launcher that holds the body and `exec`s Python, so signals reach the body. Windows
    runs no shebang and Beam looks for `name.exe`, so there the command is a `write_stand_in`
    executable that runs the body beside it in `name.py`. Returns the command's path.
    """
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    if os.name == "nt":
        script = directory / f"{name}.py"
        script.write_text(python_body, encoding="utf-8")
        return write_stand_in(directory, name, [sys.executable, "-I", script])
    command = directory / name
    launcher = f'exec {shlex.quote(sys.executable)} -I -c {shlex.quote(python_body)} "$@"\n'
    command.write_text("#!/bin/sh\n" + launcher, encoding="utf-8")
    command.chmod(0o755)
    return command


def write_stand_in(directory, name, command):
    """Write an executable `directory/name` (`name.exe` on Windows) that runs `command` followed by
    its own arguments, with its stdio, and exits with that command's status. It is the peer under
    another name, reading `command` from `name.argv` beside it (see `BeamTest.Peer`).

    It is a copy with its own mode: the built peer is read-only (Lake's artifact cache links it), a
    link or a mode-preserving copy would be too, and Windows refuses to delete or replace a read-only
    file, as cases do to their stand-ins."""
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    (directory / f"{name}.argv").write_text("\0".join(map(str, command)), encoding="utf-8")
    stand_in = Path(shutil.copyfile(_PEER, directory / exe(name)))
    stand_in.chmod(0o755)
    return stand_in


def link_directory(target, link):
    """Link a directory without the Developer Mode that Windows symlinks need.

    On Windows the link is a junction, which `shutil.rmtree` removes without following.
    """
    if os.name == "nt":
        import _winapi

        _winapi.CreateJunction(str(target), str(link))
    else:
        Path(link).symlink_to(target, target_is_directory=True)


def remove_scratch(path):
    """Remove the scratch tree `path`. A read-only entry, such as a build output from Lake's artifact
    cache, is made writable first: Windows refuses to delete it. Anything else raises."""

    def writable_then_retry(remove, target, _error):
        os.chmod(target, os.lstat(target).st_mode | stat.S_IWRITE)
        remove(target)

    shutil.rmtree(path, onexc=writable_then_retry)


def private_directory(path):
    """Create `path` as a directory only the current user can reach: mode 0700, or on Windows owned
    by that user, with a DACL of one full-access entry for them and nothing inherited."""
    path = Path(path)
    path.mkdir(mode=0o700)
    if os.name == "nt":
        # Here, not at module level: isolated scripts import this module without `psutil`.
        from . import processes

        account = host()
        user = f"{account['USERDOMAIN']}\\{account['USERNAME']}"
        # An elevated administrator's new directories belong to the Administrators group; Beam
        # requires the user as owner.
        for change in (["/setowner", user], ["/inheritance:r", "/grant:r", f"{user}:(OI)(CI)F"]):
            restricted = processes.run(["icacls", path, *change], timeout=30)
            assert restricted.returncode == 0, f"icacls {change[0]} on {path}: {restricted}"
    return path


@contextlib.contextmanager
def exclusive(path, waiting=None):
    """Hold an exclusive lock on the file `path` across processes, waiting as long as it is held.
    When another holder makes it wait, `waiting()` runs once first."""
    with open(path, "a+b") as handle:
        if not _lock(handle, blocking=False):
            if waiting is not None:
                waiting()
            _lock(handle, blocking=True)
        try:
            yield
        finally:
            if os.name == "nt":
                import msvcrt

                handle.seek(0)
                msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
            else:
                import fcntl

                fcntl.flock(handle, fcntl.LOCK_UN)


def _lock(handle, *, blocking):
    """Lock `handle`'s file; without `blocking`, False when another holder has it."""
    if os.name == "nt":
        import msvcrt

        handle.seek(0)
        while True:
            try:
                msvcrt.locking(handle.fileno(), msvcrt.LK_LOCK if blocking else msvcrt.LK_NBLCK, 1)
                return True
            except OSError as error:
                if not blocking and error.errno == errno.EACCES:
                    return False
                # `LK_LOCK` gives up after about 10 s of contention; any other error is real.
                if not (blocking and error.errno == errno.EDEADLOCK):
                    raise
    import fcntl

    try:
        fcntl.flock(handle, fcntl.LOCK_EX if blocking else fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return False
    return True


def _inside_checkout(path):
    def has_git_layout(candidate):
        return (candidate / "HEAD").is_file() and (candidate / "objects").is_dir()

    marker = path / ".git"
    if marker.is_file():
        with marker.open("rb") as stream:
            return stream.read(8) == b"gitdir: "
    return has_git_layout(marker) or has_git_layout(path)


def validate_scratch_root(requested):
    """Resolve a scratch root and check it is an existing absolute directory outside any Git checkout."""
    requested = Path(requested)
    if not requested.is_absolute() or not requested.is_dir():
        raise ValueError(f"the scratch root must be an existing absolute directory: {requested}")
    root = requested.resolve()
    if any(_inside_checkout(parent) for parent in (root, *root.parents)):
        raise ValueError(f"the scratch root must not be inside a Git checkout: {root}")
    # `/tmp` stays unresolved: socket paths under it must stay short.
    return requested if requested == Path("/tmp") else root


def default_scratch_root():
    """`/tmp` (short enough for socket paths), or Windows' temporary directory."""
    return Path(tempfile.gettempdir() if os.name == "nt" else "/tmp")


def scratch_root():
    """The validated scratch root: `BEAM_TEST_TMP_ROOT`, or the platform default. `ValueError` if invalid."""
    return validate_scratch_root(setting(SCRATCH_ROOT) or default_scratch_root())
