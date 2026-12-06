# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Own a temporary Lake project and its installed CLI commands and foreground session."""

import os
import subprocess
import time
from contextlib import contextmanager

from .cleanup import cleanup_on_exit
from .json_wire import decode_json
from .preflight import require_installation
from .process_watchdog import run_with_watchdog
from .test_env import prepare_execution_environment


def load_target(configured, toolchain, executables):
    installation = require_installation(configured, [toolchain], executables)
    manifest = decode_json((installation / "manifest.json").read_bytes())
    # `require_installation` has already required exactly one target for this toolchain.
    target = next(t for t in manifest["components"]["targets"] if t["toolchain"] == toolchain)
    return installation, target


def _cli_response(data, evidence):
    try:
        response = decode_json(data)
    except ValueError as error:
        raise AssertionError(f"invalid CLI JSON response: {evidence!r}") from error
    assert isinstance(response, dict) and type(response.get("ok")) is bool, evidence
    payload, forbidden = ("result", "error") if response["ok"] else ("error", "result")
    assert isinstance(response.get(payload), dict) and forbidden not in response, evidence
    return response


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


class InstalledProject:
    def __init__(self, base, name, installation, target):
        self.root = base / name / "project"
        self.wrapper = installation / "bin" / ("lean-beam.exe" if os.name == "nt" else "lean-beam")
        lean = installation / target["lean"]
        self.lake = lean.parent / ("lake.exe" if os.name == "nt" else "lake")
        self.toolchain = target["toolchain"]
        self.env = prepare_execution_environment(base / name)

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
        stdout = []
        result = run_with_watchdog(
            [self.wrapper, "--root", self.root, *args],
            cwd=self.root,
            env=self.env,
            timeout=timeout,
            scratch=self.env["TMPDIR"],
            # Decode the complete, unmodified reply; the returned tails are lossy.
            observe=lambda out, _err: stdout.append(out.buffer.read()),
        )
        evidence = (args, result.returncode, result.stdout, result.stderr)
        response = _cli_response(stdout[0], evidence)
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
                ready = _cli_response(receipt, evidence())
                assert ready["ok"] is True and ready["result"].get("state") == "running", ready
                status = process.poll()
                assert status is None, ("serve exited after readiness", status, evidence())
                with cleanup_on_exit(stop):
                    yield
