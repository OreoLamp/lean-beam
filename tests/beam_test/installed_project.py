# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Own a temporary Lake project, its installed CLI commands and foreground session owners."""

import os
import shutil
import subprocess
import time
from collections.abc import Mapping
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from types import MappingProxyType

from .cleanup import cleanup_on_exit
from .json_wire import decode_json
from .mcp_scenarios import launch_mcp_client
from .preflight import admit_installation
from .process_tree import descendants, still_running
from .process_watchdog import run_json_command, run_with_watchdog
from .test_env import apply_overrides, prepare_execution_environment

_EXE = ".exe" if os.name == "nt" else ""


def _require_cli_response(response, evidence):
    assert isinstance(response, dict) and type(response.get("ok")) is bool, evidence
    payload, forbidden = ("result", "error") if response["ok"] else ("error", "result")
    assert isinstance(response.get(payload), dict) and forbidden not in response, evidence


def _decode_cli_json(data, evidence):
    try:
        return decode_json(data)
    except ValueError as error:
        raise AssertionError(f"invalid CLI JSON response: {evidence!r}") from error


def _settle_owner(process):
    if process.poll() is not None:
        return

    def reap():
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            with cleanup_on_exit(lambda: process.wait(timeout=5)):
                process.kill()

    # SIGTERM lets a foreground Beam owner settle its daemon even after a failed stop.
    with cleanup_on_exit(reap):
        process.terminate()


@dataclass(frozen=True)
class ForegroundOwner:
    """A running `serve` owner, its readiness receipt and its captured streams."""

    process: subprocess.Popen
    receipt: dict
    session_dir: Path
    stdout_path: Path
    stderr_path: Path

    @property
    def descriptor(self):
        return self.session_dir / "beam-daemon.json"

    def evidence(self):
        return (self.stdout_path.read_bytes(), self.stderr_path.read_text(encoding="utf-8", errors="replace"))


@contextmanager
def foreground_owner(command, *, session_dir, cwd, env, logs, stop, ready_timeout=120):
    """Run an installed `serve` on the explicit `session_dir` until its stdout readiness receipt.

    `command` is the complete argv; it names `session_dir` itself. On exit an owner that still runs
    is stopped by `stop(owner)` and must then exit 0. The daemon and every process the owner started
    must be gone afterwards: survivors are killed and reported, never left for `settled_resources`
    to miss or the host to inherit.
    """
    logs.mkdir(parents=True, exist_ok=True)
    stdout_path, stderr_path = logs / "owner.stdout", logs / "owner.stderr"
    with stdout_path.open("wb") as stdout, stderr_path.open("wb") as stderr:
        process = subprocess.Popen(
            command, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr, start_new_session=True
        )
    owner = None
    tracked = set()

    def settle():
        if process.poll() is None:
            tracked.update(descendants(process.pid))
            with cleanup_on_exit(lambda: _settle_owner(process)):
                if owner is not None:
                    stop(owner)
                    status = process.wait(timeout=30)
                    assert status == 0, ("owner did not exit cleanly after stop", status, owner.evidence())
            _settle_owner(process)
        survivors = still_running(tracked, 15)
        for survivor in survivors:
            survivor.kill()
        unkilled = still_running(survivors, 5)
        assert not survivors, ("owner left processes running; killed them", survivors, "unkilled", unkilled)

    with cleanup_on_exit(settle):
        deadline = time.monotonic() + ready_timeout
        while not (line := stdout_path.read_bytes()).endswith(b"\n"):
            # Track while waiting: a `serve` that exits early orphans what it already started.
            tracked.update(descendants(process.pid))
            evidence = (stdout_path.read_bytes(), stderr_path.read_text(encoding="utf-8", errors="replace"))
            assert process.poll() is None, ("serve exited before readiness", process.returncode, evidence)
            assert time.monotonic() < deadline, ("serve readiness timed out", evidence)
            time.sleep(0.05)
        response = _decode_cli_json(line, line)
        _require_cli_response(response, line)
        assert response["ok"] is True and response["result"].get("state") == "running", response
        owner = ForegroundOwner(process, response["result"], Path(session_dir), stdout_path, stderr_path)
        assert process.poll() is None, ("serve exited after readiness", process.returncode, owner.evidence())
        tracked.update(descendants(process.pid))
        yield owner


@dataclass(frozen=True)
class StagedInstallation:
    """Borrow an already staged installation. Each case owns its project and child state."""

    root: Path
    lean_by_toolchain: Mapping[str, Path]

    @classmethod
    def admit(cls, root, selectors):
        root, targets = admit_installation(root, selectors, [f"bin/lean-beam{_EXE}", f"bin/lean-beam-mcp{_EXE}"])
        return cls(root, MappingProxyType({selector: root / target["lean"] for selector, target in targets.items()}))

    def project(self, base, *, toolchain, template=None):
        """A project under `base`; `template` is a built project root to copy, which Lake trusts as is."""
        project = InstalledProject(base, self.root, self.lean_by_toolchain[toolchain], toolchain)
        if template is not None:
            shutil.copytree(template, project.root, symlinks=True)
        return project

    def mcp(self, *, cwd, timeout, **options):
        return launch_mcp_client([self.root / "bin" / f"lean-beam-mcp{_EXE}"], cwd=cwd, timeout=timeout, **options)


class InstalledProject:
    def __init__(self, base, installation, lean, toolchain):
        self.root = base / "project"
        self.session_dir = base / "session"
        self.wrapper = installation / "bin" / f"lean-beam{_EXE}"
        self.lake = lean.parent / f"lake{_EXE}"
        self.toolchain = toolchain
        self.env = prepare_execution_environment(base)

    def write(self, files, root=None):
        for name, text in files.items():
            path = (root or self.root) / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)

    def project(self, files, lakefile='name = "w"\ndefaultTargets = ["W"]\n[[lean_lib]]\nname = "W"\n'):
        self.write({"lean-toolchain": self.toolchain + "\n", "lakefile.toml": lakefile, **files})
        self.lake_run("build")

    def lake_run(self, *args, check=True, root=None):
        result = run_with_watchdog(
            [self.lake, *args], cwd=root or self.root, env=self.env, timeout=300, scratch=self.env["TMPDIR"]
        )
        if check:
            assert result.returncode == 0, (args, result.stdout, result.stderr)
        return result

    def beam(self, *args, timeout=300):
        command = [self.wrapper, "--root", self.root, "--session-dir", self.session_dir, *args]
        try:
            result, response = run_json_command(
                command, cwd=self.root, env=self.env, timeout=timeout, scratch=self.env["TMPDIR"]
            )
        except ValueError as error:
            raise AssertionError(f"invalid CLI JSON response: {args!r}: {error}") from error
        evidence = (args, result.returncode, result.stdout, result.stderr)
        _require_cli_response(response, evidence)
        assert result.returncode >= 0 and response["ok"] is (result.returncode == 0), evidence
        return response

    def ok(self, *args, timeout=300):
        response = self.beam(*args, timeout=timeout)
        assert response["ok"] is True, (args, response)
        return response["result"]

    @contextmanager
    def owner(self, **overrides):
        def stop(_owner):
            stopped = self.ok("stop", timeout=30)
            assert stopped.get("state") == "stopping" and stopped.get("changed") is True, stopped
            assert "warning" not in stopped, stopped

        command = [self.wrapper, "--root", self.root, "--session-dir", self.session_dir, "serve"]
        with foreground_owner(
            command,
            session_dir=self.session_dir,
            cwd=self.root,
            env=apply_overrides(dict(self.env), overrides),
            logs=self.root.parent / "owner",
            stop=stop,
        ) as owner:
            yield owner
