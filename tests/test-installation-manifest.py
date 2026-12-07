#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""The native writer reproduces the checked-in manifest corpus that the Lean reader consumes."""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

from beam_test.test_env import prepare_legacy_python

if __name__ == "__main__":
    prepare_legacy_python()

ROOT = Path(__file__).resolve().parent.parent


def without_build_id(rows):
    """`buildId` is the only per-build field of a materialized record."""
    return [dict(row, record={k: v for k, v in row["record"].items() if k != "buildId"}) for row in rows]


def main() -> None:
    expected = json.loads((ROOT / "tests/fixtures/installation-manifest-corpus.json").read_text(encoding="utf-8"))
    with tempfile.TemporaryDirectory(prefix="beam-manifest-contract-") as temporary:
        corpus_path = Path(temporary) / "records.json"
        subprocess.run(
            [
                sys.executable,
                "-X",
                "utf8",
                ROOT / "tests/test-native-provenance.py",
                "NativeBuildRecordTest.test_shared_manifest_contract",
            ],
            env=dict(os.environ, BEAM_MANIFEST_CORPUS_OUTPUT=str(corpus_path)),
            check=True,
            timeout=120,
        )
        actual = json.loads(corpus_path.read_text(encoding="utf-8"))
    if without_build_id(actual) != without_build_id(expected):
        raise AssertionError("the native writer no longer reproduces tests/fixtures/installation-manifest-corpus.json")


if __name__ == "__main__":
    main()
