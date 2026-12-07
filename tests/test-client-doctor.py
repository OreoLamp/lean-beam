#!/usr/bin/env python3
"""The client doctor process boundary through the public wrapper: usage, root, and output streams.

Inspection itself is owned by `beam-fast-test --filter cli.client-doctor`."""

import hashlib
import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

from beam_test.installation_fixture import stage
from beam_test.json_wire import decode_json, decode_matching_json
from beam_test.test_env import prepare_execution_environment, prepare_legacy_python

if __name__ == "__main__":
    prepare_legacy_python()


REPO = Path(__file__).resolve().parent.parent


class ClientDoctorTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if "BEAM_TEST_INSTALLATION" in os.environ:
            cls.installation = Path(os.environ["BEAM_TEST_INSTALLATION"]).resolve()
        else:
            temporary = tempfile.TemporaryDirectory(prefix="beam-client-doctor-installation-")
            cls.addClassCleanup(temporary.cleanup)
            cls.installation = Path(temporary.name).resolve()
            stage(cls.installation)
        cls.wrapper = cls.installation / "bin/lean-beam"

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="beam-client-doctor-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.home = self.root / "home"
        self.workspace = self.root / "workspace"
        self.workspace.mkdir()
        (self.workspace / ".git").mkdir()
        self.env = prepare_execution_environment(self.root)
        # Even a --version or mcp list invocation would leave this marker.
        self.executable = self.root / "bin with spaces" / "lean-beam-mcp"
        self.marker = self.root / "unexpected-execution"
        self.write(self.executable, f"#!/bin/sh\ntouch '{self.marker}'\nexit 99\n")
        self.executable.chmod(0o755)
        sentinel_bin = self.root / "client-sentinels"
        for name in ["codex", "claude", "pi", "opencode", "vibe", "agy", "lean", "lake", "elan"]:
            sentinel = sentinel_bin / name
            self.write(sentinel, self.executable.read_text())
            sentinel.chmod(0o755)
        self.env["PATH"] = str(sentinel_bin) + os.pathsep + self.env["PATH"]

    @staticmethod
    def write(path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def snapshot(self):
        result = {}
        for path in sorted(self.root.rglob("*")):
            metadata = path.lstat()
            content = None
            if stat.S_ISLNK(metadata.st_mode):
                content = os.readlink(path)
            elif stat.S_ISREG(metadata.st_mode):
                content = hashlib.sha256(path.read_bytes()).hexdigest()
            # Reads may update atime; creation, modification, permissions, and content must not change.
            result[str(path.relative_to(self.root))] = (metadata.st_mode, metadata.st_mtime_ns, content)
        return result

    def invoke_doctor(self, *args, expected, global_args=(), text=False):
        before = self.snapshot()
        command = [str(self.wrapper), *global_args, "doctor", "clients", *args]
        result = subprocess.run(
            command,
            cwd=self.workspace,
            env=self.env,
            capture_output=True,
            encoding="utf-8" if text else None,
            check=False,
            timeout=15,
        )
        self.assertEqual(result.returncode, expected, (result.stdout, result.stderr))
        self.assertEqual(before, self.snapshot(), "doctor changed inspected files or created state")
        self.assertFalse(self.marker.exists(), "doctor launched the configured executable")
        return result

    def run_doctor(self, *args, expected=0, as_json=True, global_args=()):
        if not as_json:
            return self.invoke_doctor(*args, expected=expected, global_args=global_args, text=True)
        result = self.invoke_doctor(*args, "--json", expected=expected, global_args=global_args)
        self.assertEqual(result.stderr, b"")
        report = decode_json(result.stdout)
        self.assertEqual(report["kind"], "clientInspection")
        return report

    def compare_json_formats(self, args, status):
        compact = self.invoke_doctor(*args, expected=status)
        pretty = self.invoke_doctor(*args, expected=status, global_args=("--pretty",))
        self.assertEqual(compact.stderr, b"")
        self.assertEqual(pretty.stderr, b"")
        self.assertEqual(compact.stdout.count(b"\n"), 1)
        self.assertGreater(pretty.stdout.count(b"\n"), 1)
        return decode_matching_json(compact.stdout, pretty.stdout)

    def codex_config(self):
        self.write(
            self.home / ".codex" / "config.toml",
            f"[mcp_servers.'lean-beam']\ncommand = {json.dumps(str(self.executable))}\n",
        )

    def test_explicit_root_does_not_require_a_lean_project(self):
        self.codex_config()
        before = self.snapshot()
        result = subprocess.run(
            [str(self.wrapper), "--root", str(self.workspace), "doctor", "clients", "codex", "--json"],
            cwd=self.root,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["workspace"], str(self.workspace))
        self.assertEqual(before, self.snapshot())

    def test_cli_usage_has_diagnostic_exit_status(self):
        for args in [
            ("unknown-client",),
            ("--config", "/tmp/config"),
            ("pi", "codex"),
            ("codex", "--config"),
            ("codex", "--config", "--json"),
            ("codex", "--config", "--verbose"),
            ("codex", "--config", ""),
        ]:
            if "--json" not in args:
                result = self.run_doctor(*args, expected=2, as_json=False)
                self.assertEqual(result.stdout, "")
                self.assertEqual(result.stderr.count("usage: lean-beam"), 1, result.stderr)
                args = (*args, "--json")
            result = self.invoke_doctor(*args, expected=2)
            failure = decode_json(result.stdout)
            self.assertIs(failure["ok"], False)
            self.assertEqual(failure["error"]["code"], "invalidParams")
            self.assertNotIn("kind", failure)
            self.assertEqual(result.stderr, b"")
            self.assertNotIn("usage:", failure["error"]["message"])

    def test_option_like_config_filename_can_use_a_relative_path(self):
        self.write(self.workspace / "--json", "")
        report = self.run_doctor("codex", "--config", "./--json")
        self.assertEqual(report["scope"], "explicitConfigFile")
        self.assertIn("mcp.notConfigured", [f["code"] for c in report["clients"] for f in c["findings"]])

    def test_json_formats_preserve_report_and_diagnostic_status(self):
        for contents, status in [
            (None, 0),
            ("malformed = [", 1),
            ("[mcp_servers.lean-beam]\ncommand = 'custom-launcher'\n", 2),
        ]:
            with self.subTest(status=status):
                if contents is not None:
                    self.write(self.home / ".codex/config.toml", contents)
                report = self.compare_json_formats(("codex", "--json"), status)
                self.assertEqual(report["kind"], "clientInspection")
                self.assertNotIn("ok", report)

    def test_pretty_errors_remain_separate_from_completed_inspections(self):
        for args in [("codex", "--json", "--verbose"), ("--pretty", "--json")]:
            with self.subTest(args=args):
                failure = self.compare_json_formats(args, 2)
                self.assertIs(failure["ok"], False)
                self.assertEqual(failure["error"]["code"], "invalidParams")
                self.assertNotIn("kind", failure)

    def test_failed_report_write_or_flush_never_appends_another_json(self):
        fixture = REPO / ".lake/build/bin/beam-cli-fixture"
        for severity in [0, 1, 2]:
            for stream in ["stdout-fails", "stdout-flush-fails"]:
                for format in ["compact", "pretty"]:
                    with self.subTest(severity=severity, stream=stream, format=format):
                        result = subprocess.run(
                            [str(fixture), "--client-report-output", str(severity), stream, format],
                            cwd=self.workspace,
                            env=self.env,
                            capture_output=True,
                            check=False,
                            timeout=15,
                        )
                        self.assertEqual(result.returncode, max(1, severity), result.stderr)
                        self.assertIn(b"fixture response write attempts: 1", result.stderr)
                        self.assertNotIn(b'"ok": false', result.stdout)
                        if stream == "stdout-flush-fails":
                            self.assertEqual(decode_json(result.stdout)["kind"], "clientInspection")
                        else:
                            self.assertTrue(result.stdout.startswith(b"{"), result.stdout)
                            self.assertEqual(len(result.stdout), 12)


if __name__ == "__main__":
    unittest.main()
