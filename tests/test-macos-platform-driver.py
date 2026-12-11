#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check platform driver boundaries, cleanup, failure propagation, and stdio repetition limits."""

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

from beam_test.legacy import prepare_legacy_python

if __name__ == "__main__":
    prepare_legacy_python()

ROOT = Path(__file__).resolve().parent.parent
native_spec = importlib.util.spec_from_file_location("native_qualification", ROOT / "tests/test-native-toolchain.py")
native = importlib.util.module_from_spec(native_spec)
native_spec.loader.exec_module(native)
# The driver's environment helper keeps only allowlisted variables, so each fake tool finds its
# log and the failure it should inject beside the root that `setUp` bakes into its text.
RECORDER = """import json, os, sys
from pathlib import Path
kind = Path(sys.argv[0]).name
args = sys.argv[1:]
if kind == "python3" and args[:2] == ["-E", "-S"] and Path(args[2]).name == "legacy.py":
    os.execv(sys.executable, [sys.executable, *args])
with open(ROOT / "commands.jsonl", "a") as log:
    log.write(json.dumps({"command": kind, "args": args,
                          "session_root": os.environ.get("BEAM_SESSION_ROOT"),
                          "autoload": os.environ.get("PYTEST_DISABLE_PLUGIN_AUTOLOAD")}) + "\\n")
if kind == "uv" and "-c" in args:
    print(Path(sys.argv[0]).with_name("python3"))
if kind == "lake":
    for arg in args:
        if arg.startswith("beam-"):
            binary = Path(".lake/build/bin") / arg
            binary.parent.mkdir(parents=True, exist_ok=True)
            binary.write_text(Path(__file__).read_text())
            binary.chmod(0o755)
if (ROOT / "fail").read_text() in [kind, *args]:
    sys.exit(73)
"""


class PlatformDriverTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="beam-profile-driver-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        for relative in ["tests/test-macos-platform.sh", "tests/lib/ci-steps.sh", "tests/lib/test-env.sh"]:
            destination = self.root / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / relative, destination)
        # The shell's environment helper runs `beam_test/legacy.py`, which imports its package.
        shutil.copytree(
            ROOT / "tests/beam_test", self.root / "tests/beam_test", ignore=shutil.ignore_patterns("__pycache__")
        )
        self.bin = self.root / "bin"
        self.bin.mkdir()
        for name in ["lake", "python3", "uv"]:
            script = self.bin / name
            script.write_text(f"#!{sys.executable}\nROOT = __import__('pathlib').Path({str(self.root)!r})\n" + RECORDER)
            script.chmod(0o755)
        self.log = self.root / "commands.jsonl"

    def run_driver(self, failure=None):
        self.log.write_text("")
        (self.root / "fail").write_text(failure or "")
        env = dict(os.environ, PATH=str(self.bin) + os.pathsep + os.environ["PATH"])
        result = subprocess.run(
            ["bash", "tests/test-macos-platform.sh"], cwd=self.root, env=env, capture_output=True, text=True, timeout=30
        )
        records = [json.loads(line) for line in self.log.read_text().splitlines()]
        self.assertTrue(records, result)
        # The uv sync and the build precede the owned session root.
        for record in records[:2]:
            self.assertIsNone(record["session_root"], result)
        for record in records[2:]:
            if ".lake/build/bin/beam-test-engine" in record["args"]:
                # beam-test-engine refuses a session root: its cases own their sessions.
                self.assertIsNone(record["session_root"], record)
            else:
                self.assertFalse(Path(record["session_root"]).parent.exists(), result)
        return result, records

    def test_platform_boundaries_and_owned_cleanup(self):
        result, records = self.run_driver()
        self.assertEqual(result.returncode, 0, result)
        sync, build = records[:2]
        self.assertEqual(
            (sync["command"], sync["args"]),
            (
                "uv",
                [
                    "--no-config",
                    "run",
                    "--locked",
                    "--no-env-file",
                    "python",
                    "-c",
                    "import sys; print(sys.executable)",
                ],
            ),
        )
        self.assertEqual(build["command"], "lake")
        for target in ["beam-test-engine", "beam-installation-stage-fixture", "beam-lake-helper-client-fixture"]:
            self.assertIn(target, build["args"])
        commands = [(r["command"], r["args"]) for r in records]
        self.assertIn(
            (
                "python3",
                [
                    "-m",
                    "pytest",
                    "-c",
                    "pyproject.toml",
                    "-p",
                    "no:cacheprovider",
                    "-m",
                    "component",
                    "tests/py/test_installation_entrypoints.py",
                ],
            ),
            commands,
        )
        platform_filters = [
            "cli.args.",
            "cli.presentation.",
            "cli.daemon-control.",
            "cli.broker-client.",
            "cli.stderr-capture.",
            "broker.output.",
            "installation.prune.",
        ]
        engine = ["tests/lib/process_watchdog.py", "--timeout", "90", "--", ".lake/build/bin/beam-test-engine"]
        for prefix in platform_filters:
            # Every group runs under the watchdog with the driver's own engine scratch.
            self.assertTrue(
                any(
                    command == "python3" and args[:-2] == [*engine, "--filter", prefix] and args[-2] == "--scratch"
                    for command, args in commands
                ),
                prefix,
            )
        self.assertEqual(records[-1]["args"][-3:-2], ["installation.prune."])
        (pytest_record,) = [r for r in records if r["args"][:2] == ["-m", "pytest"]]
        self.assertEqual(pytest_record["autoload"], "1")

        # Compose the real native preflight with the actual shell driver's recorded calls.
        # Each source contract must have exactly one owner in the representative profile.
        sdk = self.root / "providing SDK"
        env = {"LEAN_SYSROOT": str(sdk)}
        synced = subprocess.CompletedProcess([], 0, "project python\n", "")
        with mock.patch.object(native, "run", return_value=synced) as run:
            native.run_ordinary_source_checks(sdk, env)
        leaves = []
        for record in records[2:]:
            arguments = record["args"]
            leaves.append(
                arguments[arguments.index("--filter") + 1] if "--filter" in arguments else Path(arguments[-1]).name
            )
        uv_project = ["uv", "--no-config", "run", "--locked", "--no-env-file", "--project", str(ROOT)]
        for call in run.call_args_list:
            arguments = list(map(str, call.args[0]))
            if arguments[0] == "uv":
                # The sync keeps the host's uv state; only pytest runs under the owned environment.
                self.assertNotIn("env", call.kwargs)
                self.assertEqual(arguments, [*uv_project, "python", "-c", "import sys; print(sys.executable)"])
            elif arguments[0] == "project python":
                self.assertEqual(call.kwargs["env"], {**env, "PYTEST_DISABLE_PLUGIN_AUTOLOAD": "1"})
                self.assertEqual(arguments[1:5], ["-X", "utf8", "-m", "pytest"])
                leaves.extend(Path(argument).name for argument in arguments[arguments.index("component") + 1 :])
            elif arguments[1] == "-X":
                self.assertIs(call.kwargs["env"], env)
                self.assertEqual(arguments[2], "utf8")
                leaves.append(Path(arguments[3]).name)
            else:
                self.assertEqual(arguments[1:5], [str(ROOT / "tests/lib/process_watchdog.py"), "--timeout", "30", "--"])
                self.assertEqual(Path(arguments[5]).name.removesuffix(".exe"), "beam-test-engine")
                self.assertEqual(arguments[6], "--filter")
                self.assertEqual(arguments[8], "--scratch")
                self.assertEqual(call.kwargs["env"], {**env, "LEAN_ABORT_ON_PANIC": "1"})
                leaves.append(arguments[7])
        self.assertEqual(
            Counter(leaves),
            Counter(
                [
                    *platform_filters,
                    "test_installation_entrypoints.py",
                    "broker.backend-process.",
                    "broker.workspace-output.",
                    "broker.transport.",
                    "installation.transaction.",
                    "broker.publication.",
                    "installation.prune-lock.",
                    "installation.construction.",
                    "installation.lookup.",
                    "installation.manifest.",
                    "system.exact-leaf.",
                    "cli.client-doctor.",
                    "test-save-trace-format.py",
                    "test_installation_manifest.py",
                    "test_installation_construction.py",
                    "test_installation_lookup_remedy.py",
                ]
            ),
        )
        self.assertEqual(len(records), len(platform_filters) + 3, records)
        (trace_call,) = [
            call
            for call in run.call_args_list
            if str(ROOT / "tests/test-save-trace-format.py") in list(map(str, call.args[0]))
        ]
        self.assertEqual(trace_call.args[0][-2:], ["--lean-prefix", sdk])

    def test_failure_stops_and_preserves_status(self):
        for failure in [".lake/build/bin/beam-test-engine", "tests/py/test_installation_entrypoints.py"]:
            with self.subTest(failure=failure):
                result, records = self.run_driver(failure)
                self.assertEqual(result.returncode, 73, result)
                self.assertFalse(any(r["args"][-1:] == ["installation.prune."] for r in records))


class NativeSourceChecksTest(unittest.TestCase):
    def test_failure_stops_and_preserves_exception(self):
        failure = RuntimeError("portable source check failed")
        with (
            mock.patch.object(native, "run", side_effect=[None, None, failure]) as run,
            self.assertRaises(RuntimeError) as raised,
        ):
            native.run_ordinary_source_checks(Path("SDK"), {})
        self.assertIs(raised.exception, failure)
        self.assertEqual(run.call_count, 3)

    @unittest.skipIf(os.name == "nt", "Windows also probes its native headers before source checks")
    def test_qualification_runs_source_checks_after_ordinary_build(self):
        sdk = ROOT / "fixture SDK"
        reached = RuntimeError("source checks reached")
        completed = subprocess.CompletedProcess([], 0, "fixture-commit\n", "")
        with (
            tempfile.TemporaryDirectory(prefix="beam-native-profile-") as scratch,
            mock.patch.object(native, "require_loopback"),
            mock.patch.object(native, "run", return_value=completed) as run,
            mock.patch.object(native, "run_ordinary_source_checks", side_effect=reached) as checks,
            self.assertRaises(RuntimeError) as raised,
        ):
            native.qualify(SimpleNamespace(skip_build=False), sdk, Path(scratch).resolve())
        self.assertIs(raised.exception, reached)
        checks.assert_called_once()
        ordinary_build = run.call_args_list[-1]
        self.assertEqual(
            ordinary_build.args[0][:6],
            [sdk / "bin/lake", "--reconfigure", "-KbeamToolchain=false", "--no-cache", "build", "beam-cli"],
        )
        self.assertEqual(checks.call_args.args[0], sdk)
        self.assertIs(checks.call_args.args[1], ordinary_build.kwargs["env"])
        self.assertEqual(checks.call_args.args[1]["LEAN_SYSROOT"], str(sdk))


class StdioRepetitionsTest(unittest.TestCase):
    def test_nonpositive_counts_are_rejected_before_starting_scenarios(self):
        for option in ["--iterations", "--restart-cycles"]:
            for value in ["0", "-1"]:
                with self.subTest(option=option, value=value):
                    result = subprocess.run(
                        [sys.executable, str(ROOT / "tests/test-mcp-stdio.py"), option, value],
                        capture_output=True,
                        text=True,
                        timeout=15,
                    )
                    self.assertEqual(result.returncode, 2, result)
                    self.assertIn("must both be positive", result.stderr)
                    self.assertEqual(result.stdout, "", result)


if __name__ == "__main__":
    unittest.main()
