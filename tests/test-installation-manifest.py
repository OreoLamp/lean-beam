#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""Both production validators consume the same writer-generated structural corpus."""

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


def run_reader(reader: Path, corpus_path: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run([reader, corpus_path], check=False, capture_output=True, text=True, timeout=30)


def require_reader_diagnostic(reader: Path, corpus_path: Path, expected: str) -> None:
    result = run_reader(reader, corpus_path)
    if result.returncode != 1 or result.stdout or expected not in result.stderr:
        raise AssertionError(
            f"Lean reader did not reject with {expected!r}: "
            f"status={result.returncode}, stdout={result.stdout!r}, stderr={result.stderr!r}"
        )


def main() -> None:
    declared_cases = json.loads(
        (ROOT / "tests/fixtures/installation-manifest-contract.json").read_text(encoding="utf-8")
    )
    declared_pairs = [(case["name"], case["valid"]) for case in declared_cases]
    declared_ids = [case_id for case_id, _ in declared_pairs]
    suffix = ".exe" if os.name == "nt" else ""
    reader = ROOT / ".lake/build/bin" / ("beam-installation-manifest-test" + suffix)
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
        corpus = json.loads(corpus_path.read_text(encoding="utf-8"))
        materialized_pairs = [(case["name"], case["valid"]) for case in corpus]
        if materialized_pairs != declared_pairs:
            raise AssertionError(
                "manifest handoff rows differ from fixture: "
                f"fixture={declared_pairs!r}, materialized={materialized_pairs!r}"
            )

        result = run_reader(reader, corpus_path)
        try:
            consumed_ids = json.loads(result.stdout)
        except json.JSONDecodeError as error:
            raise AssertionError(
                f"Lean reader did not emit a JSON ID array: stdout={result.stdout!r}, stderr={result.stderr!r}"
            ) from error
        if result.returncode != 0 or consumed_ids != declared_ids:
            raise AssertionError(
                "Lean reader did not consume the exact fixture ID sequence: "
                f"status={result.returncode}, expected={declared_ids!r}, "
                f"actual={consumed_ids!r}, stderr={result.stderr!r}"
            )

        # Each class-vacancy fault holds the other rows unchanged so its cause is decisive.
        malformed = [
            ("empty rows", [], "manifest corpus materializes no cases"),
            (
                "missing accepted row",
                [row for row in corpus if not row["valid"]],
                "manifest corpus has no accepted case",
            ),
            ("missing rejected row", [row for row in corpus if row["valid"]], "manifest corpus has no rejected case"),
        ]
        for case_name, rows, expected in malformed:
            candidate_path = Path(temporary) / f"{case_name.replace(' ', '-')}.json"
            candidate_path.write_text(json.dumps(rows), encoding="utf-8")
            require_reader_diagnostic(reader, candidate_path, expected)


if __name__ == "__main__":
    main()
