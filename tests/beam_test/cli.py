# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""`beam-test` entry point.

Only `unit` runs here so far. The other suites still run through the `tests/test-*.sh` runners
until the orchestrator cutover (TEST_SUITE_TODO T3).
"""

from pathlib import Path
import subprocess
import sys
import tempfile

from .test_env import prepare_execution_environment, require_unoptimized_python

ROOT = Path(__file__).resolve().parents[2]
SUITES = ("unit", "fast", "slow", "lsp", "install", "maintainer", "lint", "all")
USAGE = f"usage: beam-test {{{'|'.join(SUITES)}}} [pytest arguments for unit]"


def main(argv=None):
    require_unoptimized_python()
    args = sys.argv[1:] if argv is None else list(argv)
    if not args or args[0] not in SUITES:
        print(USAGE, file=sys.stderr)
        return 2
    suite, rest = args[0], args[1:]
    if suite != "unit":
        print(f"beam-test {suite}: not implemented yet; use the tests/test-*.sh runners",
              file=sys.stderr)
        return 2
    with tempfile.TemporaryDirectory(prefix="beam-test-unit-") as root:
        return subprocess.call(
            [sys.executable, "-m", "pytest", "-m", "unit", *rest], cwd=ROOT,
            env=prepare_execution_environment(
                Path(root).resolve(), overrides={"PYTEST_DISABLE_PLUGIN_AUTOLOAD": "1"},
            ),
        )
