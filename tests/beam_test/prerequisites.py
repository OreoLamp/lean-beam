# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The needs table: the closed vocabulary of host prerequisites that cases in both engines declare.

A run-level need is checked once per run, by `unavailable`; the runner passes the unavailable set
to both engines, which report each case that needs one as `host-skip`. An in-case need can only be
observed inside the case, which calls `host_skip` (Python) or `hostSkip` (Lean) with it. A
platform-specific need is declared together with `on`, so other platforms never run the case and
`--forbid-host-skips` stays satisfiable there. `loopback` and `lean-worker` are not optional: when
they are missing, the run fails before any case starts.
"""

from __future__ import annotations

import os
import shutil
import socket
import tempfile
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class Need:
    meaning: str
    # Returns why the need is unavailable on this host, or None. In-case needs have no check here.
    check: Callable[[Path], str | None] | None
    # Unavailable fails the run instead of skipping its cases.
    required: bool = False


def _loopback(_scratch):
    try:
        # Both ends: a host can allow the listener but not the connection (loopback down).
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            with socket.create_connection(listener.getsockname(), timeout=5):
                pass
    except OSError as error:
        return f"IPv4 loopback TCP is unavailable ({error}); run on a host that permits local TCP connections"
    return None


def _unprivileged(_scratch):
    if os.name == "posix" and os.geteuid() == 0:
        return "run as an unprivileged user: root bypasses the permission bits these cases observe"
    return None


def _link(kind):
    def check(scratch):
        try:
            with tempfile.TemporaryDirectory(dir=scratch, prefix=f"{kind}-probe-") as directory:
                target = Path(directory) / "target"
                target.write_bytes(b"")
                if kind == "symlinks":
                    (Path(directory) / "link").symlink_to(target)
                else:
                    os.link(target, Path(directory) / "link")
        except OSError as error:
            remedy = "enable Developer Mode on Windows" if kind == "symlinks" and os.name == "nt" else ""
            return f"the scratch filesystem at {scratch} cannot create {kind} ({error}) {remedy}".rstrip()
        return None

    return check


def _tool(name):
    def check(_scratch):
        return None if shutil.which(name) else f"install `{name}` and put it on PATH"

    return check


def _bwrap(scratch):
    if (path := shutil.which("bwrap")) is None:
        return "install bubblewrap (`bwrap`) and put it on PATH"
    # Imported here: the table itself stays importable without psutil.
    from .processes import run

    probe = run(
        [
            path,
            "--ro-bind",
            "/",
            "/",
            "--dev-bind",
            "/dev",
            "/dev",
            "--proc",
            "/proc",
            "--unshare-pid",
            "--",
            "/bin/true",
        ],
        timeout=30,
        scratch=scratch,
    )
    if probe.returncode:
        return f"run on a host that permits bwrap PID namespaces ({probe.stderr.strip()})"
    return None


NEEDS: dict[str, Need] = {
    "lean-worker": Need("the case starts a real Lean server with the Beam plugin", None, required=True),
    "loopback": Need("IPv4 TCP on 127.0.0.1", _loopback, required=True),
    "unprivileged": Need("permission bits bind this process (not root)", _unprivileged),
    "symlinks": Need("the scratch filesystem creates real symlinks", _link("symlinks")),
    "hardlinks": Need("the scratch filesystem creates hard links", _link("hardlinks")),
    "elan": Need("the `elan` command (real toolchain links)", _tool("elan")),
    "bash": Need("host `bash`, to run the shell commands Beam prints as remedies (posix)", _tool("bash")),
    "zip": Need("host `zip`, for the present-tool branch of `feedback-report --bundle zip` (posix)", _tool("zip")),
    "bwrap": Need("bubblewrap with PID namespaces (linux)", _bwrap),
    "readelf": Need("ELF inspection with `readelf` (linux)", _tool("readelf")),
    # Observable only inside the case.
    "filesystem-root-discovery": Need("the filesystem root has no `lean-toolchain`", None),
    "shared-library-closure": Need("the ELF runtime library closure can be inspected (linux)", None),
    "nonstandard-sdk-adapter": Need(
        "the host SDK's `lake` is a native executable that can model a relocated SDK", None
    ),
    "foreign-owned-directory": Need("a directory owned by another user is observable (posix)", None),
}


def require_known(needs, where):
    """Fail for a need the table does not define."""
    if unknown := sorted(set(needs) - NEEDS.keys()):
        raise ValueError(f"{where}: unknown need(s) {unknown}; the needs table in beam_test.prerequisites defines them")


def unavailable(needs, scratch):
    """Check each run-level need once; return the unavailable ones with their reasons."""
    require_known(needs, "selected cases")
    found = {}
    for name in sorted(set(needs)):
        if (check := NEEDS[name].check) is not None and (reason := check(Path(scratch))) is not None:
            found[name] = reason
    return found


class HostSkip(Exception):
    """A case ended because an in-case need is unavailable on this host."""

    def __init__(self, need, reason):
        require_known([need], "host_skip")
        super().__init__(f"{need}: {' '.join(str(reason).split())}")
        self.need = need
