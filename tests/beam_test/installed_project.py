# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Own a temporary Lake project, its installed CLI commands and foreground session owners."""

import os
import re
import shutil
import subprocess
from collections.abc import Mapping
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from types import MappingProxyType

from .cleanup import cleanup_on_exit
from .json_wire import decode_json
from .mcp_scenarios import launch_mcp_client
from .polling import wait_until
from .preflight import admit_installation
from .process_tree import descendants, still_running
from .process_watchdog import run_json_command, run_with_watchdog
from .test_env import apply_overrides, prepare_execution_environment

_EXE = ".exe" if os.name == "nt" else ""
# How long an owner's daemon and backends may take to exit after the owner does.
DESCENDANT_SETTLE_SECONDS = 15

W_PROVIDERS = {
    "ordinary": "namespace Provider\ndef value : Nat := 7\ntheorem value_eq : value = 7 := rfl\nend Provider\n",
    "module": (
        "module\n\nnamespace ModuleProvider\n@[expose] public def value : Nat := 7\n"
        "public theorem value_eq : value = 7 := rfl\nend ModuleProvider\n"
    ),
}
# The library `W` that conftest's `w_template` builds once per session for installed cases.
W_TEMPLATE = {
    "W.lean": "import W.B\nimport W.Value\nimport W.Consumer\nimport W.ModuleConsumer\n",
    "W/A.lean": "def a : Nat := 1\n",
    "W/B.lean": "import W.A\ndef b : Nat := a\n",
    "W/Value.lean": "def bVal : Nat := 1\n",
    "W/Provider.lean": W_PROVIDERS["ordinary"],
    "W/Consumer.lean": "import W.Provider\nexample : Provider.value = 7 := Provider.value_eq\n",
    "W/ModuleProvider.lean": W_PROVIDERS["module"],
    "W/ModuleConsumer.lean": "import W.ModuleProvider\nexample : ModuleProvider.value = 7 := ModuleProvider.value_eq\n",
}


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


class ForegroundOwner:
    """A started `serve` owner and its captured streams; `receipt` is set once it is ready.

    Every check records the processes the owner has started, since a `serve` that exits or is
    killed orphans them; `foreground_owner` requires all of them gone on exit.
    """

    def __init__(self, process, session_dir, stdout_path, stderr_path):
        self.process = process
        self.session_dir = Path(session_dir)
        self.stdout_path = stdout_path
        self.stderr_path = stderr_path
        self.receipt = None
        self.tracked = set()

    @property
    def descriptor(self):
        return self.session_dir / "beam-daemon.json"

    def track(self):
        self.tracked.update(descendants(self.process.pid))

    def stderr(self):
        return self.stderr_path.read_text(encoding="utf-8", errors="replace")

    def evidence(self):
        return (self.stdout_path.read_bytes(), self.stderr())

    def require_waiting(self):
        """The owner still runs and has not reported readiness."""
        self.track()
        status = self.process.poll()
        assert status is None, ("serve exited before readiness", status, self.evidence())
        assert self.stdout_path.stat().st_size == 0, ("serve was ready too early", self.evidence())

    def ready(self, timeout=120):
        """Wait for the stdout readiness receipt; record and return its result."""

        def reported():
            self.track()
            if self.stdout_path.read_bytes().endswith(b"\n"):
                return True
            status = self.process.poll()
            assert status is None, ("serve exited before readiness", status, self.evidence())
            return False

        wait_until(reported, "serve readiness", timeout=timeout, interval=0.05, evidence=self.evidence)
        line = self.stdout_path.read_bytes()
        response = _decode_cli_json(line, line)
        _require_cli_response(response, line)
        assert response["ok"] is True and response["result"].get("state") == "running", (response, self.stderr())
        assert self.process.poll() is None, ("serve exited after readiness", self.process.returncode, self.evidence())
        self.track()
        self.receipt = response["result"]
        return self.receipt


@contextmanager
def foreground_owner(command, *, session_dir, cwd, env, logs, stop, wait_ready=True, ready_timeout=120):
    """Run an installed `serve` on the explicit `session_dir`, by default until it is ready.

    `command` is the complete argv; it names `session_dir` itself. With `wait_ready=False` the owner
    is yielded at once and the case calls `ready()` itself. On exit an owner that still runs is
    stopped by `stop(owner)` once ready, and must then exit 0; one that never became ready is
    terminated. The daemon and every process the owner started must be gone afterwards: survivors
    are killed and reported, never left for `settled_resources` to miss or the host to inherit.
    """
    logs.mkdir(parents=True, exist_ok=True)
    stdout_path, stderr_path = logs / "owner.stdout", logs / "owner.stderr"
    with stdout_path.open("wb") as stdout, stderr_path.open("wb") as stderr:
        process = subprocess.Popen(
            command, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr, start_new_session=True
        )
    owner = ForegroundOwner(process, session_dir, stdout_path, stderr_path)

    def stop_owner():
        if process.poll() is not None:
            return
        owner.track()
        # A failed or refused stop still terminates the owner.
        with cleanup_on_exit(lambda: _settle_owner(process)):
            if owner.receipt is not None:
                stop(owner)
                status = process.wait(timeout=30)
                assert status == 0, ("owner did not exit cleanly after stop", status, owner.evidence())

    def reap_descendants():
        survivors = still_running(owner.tracked, DESCENDANT_SETTLE_SECONDS)
        for survivor in survivors:
            survivor.kill()
        unkilled = still_running(survivors, 5)
        assert not survivors, ("owner left processes running; killed them", survivors, "unkilled", unkilled)

    # The descendants are reaped even when stopping the owner fails.
    with cleanup_on_exit(reap_descendants), cleanup_on_exit(stop_owner):
        if wait_ready:
            owner.ready(ready_timeout)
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

    def read_staged_identity(self):
        """The manifest, after checking the identity fields its version reports print."""
        manifest = decode_json((self.root / "manifest.json").read_bytes())
        assert re.fullmatch(r"[0-9a-f]{64}", manifest.get("payloadHash", "")), manifest
        assert re.fullmatch(r"[0-9a-f]{40}", manifest.get("sourceCommit", "")), manifest
        return manifest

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
            path.write_text(text, encoding="utf-8", newline="")

    def project(self, files, lakefile='name = "w"\ndefaultTargets = ["W"]\n[[lean_lib]]\nname = "W"\n'):
        self.write({"lean-toolchain": self.toolchain + "\n", "lakefile.toml": lakefile, **files})
        self.lake_run("build")

    def module_artifacts(self, module):
        """Every file Lake built for the dotted `module`: outputs, traces and output hashes."""
        *package, leaf = module.split(".")
        build = self.root / ".lake/build"
        return sorted(path for tree in ("lib/lean", "ir") for path in build.joinpath(tree, *package).glob(leaf + ".*"))

    def cli_argv(self, *args, wrapper=None):
        """A CLI command on this project and its explicit session directory."""
        return [wrapper or self.wrapper, "--root", self.root, "--session-dir", self.session_dir, *args]

    def lake_run(self, *args, check=True, root=None):
        result = run_with_watchdog(
            [self.lake, *args], cwd=root or self.root, env=self.env, timeout=300, scratch=self.env["TMPDIR"]
        )
        if check:
            assert result.returncode == 0, (args, result.stdout, result.stderr)
        return result

    def beam(self, *args, timeout=300):
        command = self.cli_argv(*args)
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
    def owner(self, *, wait_ready=True, **overrides):
        def stop(_owner):
            stopped = self.ok("stop", timeout=30)
            assert stopped.get("state") == "stopping" and stopped.get("changed") is True, stopped
            assert "warning" not in stopped, stopped

        with foreground_owner(
            self.cli_argv("serve"),
            session_dir=self.session_dir,
            cwd=self.root,
            env=apply_overrides(dict(self.env), overrides),
            logs=self.root.parent / "owner",
            stop=stop,
            wait_ready=wait_ready,
        ) as owner:
            yield owner
