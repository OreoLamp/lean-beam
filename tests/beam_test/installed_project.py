# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Own a temporary Lake project and its installed CLI commands and foreground session."""

import os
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
from .process_watchdog import run_json_command, run_with_watchdog
from .test_env import prepare_execution_environment

_EXE = ".exe" if os.name == "nt" else ""


def load_target(configured, toolchain, executables):
    installation, targets = admit_installation(configured, [toolchain], executables)
    return installation, targets[toolchain]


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
class StagedInstallation:
    """Borrow an already staged installation. Each case owns its project and child state."""

    root: Path
    lean_by_toolchain: Mapping[str, Path]

    @classmethod
    def admit(cls, root, selectors):
        root, targets = admit_installation(root, selectors, [f"bin/lean-beam{_EXE}", f"bin/lean-beam-mcp{_EXE}"])
        return cls(root, MappingProxyType({selector: root / target["lean"] for selector, target in targets.items()}))

    def project(self, base, *, toolchain):
        return InstalledProject(base, self.root, self.lean_by_toolchain[toolchain], toolchain)

    def mcp(self, *, cwd, timeout, **options):
        return launch_mcp_client([self.root / "bin" / f"lean-beam-mcp{_EXE}"], cwd=cwd, timeout=timeout, **options)


class InstalledProject:
    def __init__(self, base, installation, lean, toolchain):
        self.root = base / "project"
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
        command = [self.wrapper, "--root", self.root, *args]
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
        stdout_path = self.root.parent / "owner.stdout"
        stderr_path = self.root.parent / "owner.stderr"

        def evidence():
            return (stdout_path.read_bytes(), stderr_path.read_text(encoding="utf-8", errors="replace"))

        with stdout_path.open("wb") as stdout, stderr_path.open("wb") as stderr:
            process = subprocess.Popen(
                [self.wrapper, "--root", self.root, "serve"],
                cwd=self.root,
                env={**self.env, **overrides},
                stdin=subprocess.DEVNULL,
                stdout=stdout,
                stderr=stderr,
            )

            def stop():
                stopped = self.ok("stop", timeout=30)
                assert stopped.get("state") == "stopping" and stopped.get("changed") is True, stopped
                assert "warning" not in stopped, stopped
                status = process.wait(timeout=30)
                assert status == 0, (status, evidence())

            with cleanup_on_exit(lambda: _settle_owner(process)):
                deadline = time.monotonic() + 60
                while not (receipt := stdout_path.read_bytes()).endswith(b"\n"):
                    status = process.poll()
                    assert status is None, ("serve exited before readiness", status, evidence())
                    assert time.monotonic() < deadline, ("serve readiness timed out", evidence())
                    time.sleep(0.05)
                ready_evidence = evidence()
                ready = _decode_cli_json(receipt, ready_evidence)
                _require_cli_response(ready, ready_evidence)
                assert ready["ok"] is True and ready["result"].get("state") == "running", ready
                status = process.poll()
                assert status is None, ("serve exited after readiness", status, evidence())
                with cleanup_on_exit(stop):
                    yield
