#!/usr/bin/env python3
"""Project doctor streams and exit status through the CLI process.

The report contract is owned by `beam-fast-test --filter cli.daemon-control.project-doctor-report`."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from beam_test.installation_fixture import stage
from beam_test.test_env import prepare_execution_environment, prepare_legacy_python

REPO_ROOT = Path(__file__).resolve().parents[1]


class PartialSetupDoctorTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="beam-doctor-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        installation = (
            Path(os.environ["BEAM_TEST_INSTALLATION"])
            if "BEAM_TEST_INSTALLATION" in os.environ
            else self.root / "installation"
        )
        if "BEAM_TEST_INSTALLATION" not in os.environ:
            stage(installation)
        self.cli = installation / "libexec/beam-cli"
        self.project = self.root / "project"
        self.project.mkdir()
        fake_bin = self.root / "bin"
        fake_bin.mkdir()
        elan = fake_bin / "elan"
        elan.write_text(
            "#!/bin/sh\n"
            'printf "%s\\n" "$*" >> "$BEAM_TEST_ELAN_LOG"\n'
            'echo "fixture: toolchain is not installed" >&2\n'
            "exit 1\n"
        )
        elan.chmod(0o755)
        self.elan_log = self.root / "elan.log"
        self.env = prepare_execution_environment(
            self.root,
            overrides={
                "BEAM_HOME": REPO_ROOT,
                "ELAN_HOME": self.root / "elan",
                "PATH": str(fake_bin) + os.pathsep + os.environ["PATH"],
                "BEAM_TEST_ELAN_LOG": self.elan_log,
            },
        )

    def doctor(self, *selectors, stdout=subprocess.PIPE, json_output=False, pretty=False, args=()):
        return subprocess.run(
            [
                str(self.cli),
                *(["--pretty"] if pretty else []),
                "--root",
                str(self.project),
                *selectors,
                "doctor",
                *args,
                *(["--json"] if json_output else []),
            ],
            env=self.env,
            text=True,
            stdout=stdout,
            stderr=subprocess.PIPE,
            timeout=15,
            check=False,
        )

    def test_default_failure_is_one_text_report(self):
        (self.project / "lean-toolchain").write_text("missing-doctor-compiler\n")
        result = self.doctor()
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr.count("unavailable locally"), 1)
        self.assertIn("daemon status: absent", result.stderr)
        self.assertIn("daemon incidents: none", result.stderr)
        self.assertNotIn('"ok"', result.stderr)
        self.assertFalse((self.project / ".beam").exists())
        self.assertFalse(self.elan_log.exists())

    def test_argument_errors_respect_the_selected_format(self):
        for pretty in [False, True]:
            result = self.doctor(args=("--unknown",), pretty=pretty)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stdout, "")
            self.assertIn("doctor [--json]", result.stderr)
            result = self.doctor(args=("--unknown",), json_output=True, pretty=pretty)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stderr, "")
            self.assertEqual(json.loads(result.stdout)["error"]["code"], "invalidParams")
            self.assertEqual(result.stdout.count("\n") > 1, pretty)
        for json_output in [False, True]:
            args = [str(self.cli), "--root", str(self.project / "missing"), "doctor"]
            if json_output:
                args.append("--json")
            result = subprocess.run(args, env=self.env, text=True, capture_output=True, timeout=15)
            self.assertEqual(result.returncode, 2)
            if json_output:
                self.assertEqual(result.stderr, "")
                self.assertEqual(json.loads(result.stdout)["error"]["code"], "invalidParams")
            else:
                self.assertEqual(result.stdout, "")
                self.assertIn("beam:", result.stderr)

    def test_failed_output_never_appends_json(self):
        fixture = REPO_ROOT / ".lake/build/bin/beam-cli-fixture"
        for mode in ["text", "json"]:
            for stream in ["stdout-fails", "stdout-flush-fails"]:
                with self.subTest(mode=mode, stream=stream):
                    result = subprocess.run(
                        [str(fixture), "--doctor-report-output", mode, stream],
                        cwd=self.project,
                        env=self.env,
                        text=True,
                        capture_output=True,
                        timeout=15,
                    )
                    self.assertEqual(result.returncode, 1)
                    self.assertIn("fixture response write attempts: 1", result.stderr)
                    self.assertNotIn('"ok":false', result.stdout)
                    self.assertNotIn('"ok": false', result.stdout)
                    if mode == "json" and stream == "stdout-flush-fails":
                        self.assertTrue(json.loads(result.stdout)["ok"])


if __name__ == "__main__":
    prepare_legacy_python()
    unittest.main()
