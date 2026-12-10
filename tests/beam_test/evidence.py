# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Keep a failed case's evidence packet, and export a copy without touching existing evidence.

`tests/py/conftest.py` registers this module as a pytest plugin. A case requests `failure_evidence`
and writes its packet there. Nothing is copied while the case passes.
"""

import contextlib
import re
import shutil
import sys
import tempfile
from pathlib import Path

import pytest

_FAILED = pytest.StashKey[bool]()
_PACKET = pytest.StashKey[Path]()


def export_packet(packet, root, label):
    """Copy `packet` into a new directory under `root` and return that directory.

    Only missing parents of `root` and one fresh `mkdtemp` child are created. Nothing already under
    `root` is written, replaced or removed, so any directory, even `$HOME`, is a safe root.
    """
    root = Path(root)
    root.mkdir(parents=True, exist_ok=True)
    prefix = re.sub(r"[^A-Za-z0-9._-]+", "-", label).strip("-") + "-"
    destination = Path(tempfile.mkdtemp(prefix=prefix, dir=root))
    shutil.copytree(packet, destination, symlinks=True, dirs_exist_ok=True)
    return destination


def retain_failure_evidence(packet, root, label):
    """Say where a failed case's packet is. A copy failure is reported, never raised."""
    if not root:
        return f"failure evidence kept at {packet}"
    try:
        destination = export_packet(packet, root, label)
    except OSError as error:
        return f"could not copy failure evidence to {root}: {error}; it remains at {packet}"
    return f"failure evidence copied to {destination}"


def pytest_addoption(parser):
    parser.getgroup("beam").addoption(
        "--beam-evidence-root", metavar="DIR", help="copy each failed test's evidence packet under DIR"
    )


@pytest.hookimpl(wrapper=True)
def pytest_runtest_makereport(item, call):
    """Export once the teardown report exists, so a failed fixture teardown counts as well."""
    report = yield
    if report.failed:
        item.stash[_FAILED] = True
    packet = item.stash.get(_PACKET, None)
    if report.when == "teardown" and packet is not None and item.stash.get(_FAILED, False):
        message = retain_failure_evidence(packet, item.config.getoption("--beam-evidence-root"), item.name)
        capture = item.config.pluginmanager.getplugin("capturemanager")  # absent under `-p no:capture`
        with capture.global_and_fixture_disabled() if capture else contextlib.nullcontext():
            print(message, file=sys.stderr, flush=True)
    return report


@pytest.fixture
def failure_evidence(request, tmp_path):
    """A packet directory in the case's workspace.

    The workspace is never removed here. If setup, the call or any fixture teardown failed, the
    teardown report copies the packet to a new directory under `--beam-evidence-root` when that is
    given. A copy failure is printed and leaves the case's own failure as its only result.
    """
    packet = tmp_path / "evidence"
    packet.mkdir()
    request.node.stash[_PACKET] = packet
    return packet
