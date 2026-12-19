#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""Entry point for target-Lake trace readers, run per toolchain by test-beam-toolchain-compat.sh.

The checks live in `beam_test.save_trace`; the component case runs the reader on the repository SDK.
"""

import argparse
import os
import tempfile
from pathlib import Path

from beam_test.legacy import (
    prepare_execution_environment,
    prepare_legacy_python,
    require_executable,
    require_fixture_filesystem,
    require_pinned_sdk,
)
from beam_test.save_trace import check_target_lake_reads_trace
from beam_test.scratch import separate_from_lake_cache

if __name__ == "__main__":
    prepare_legacy_python()

REPO = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lean-prefix", action="append", type=Path)
    parser.add_argument("--keep", type=Path)
    args = parser.parse_args()
    suffix = ".exe" if os.name == "nt" else ""
    fixture = REPO / ".lake/build/bin" / ("beam-lake-helper-client-fixture" + suffix)
    require_executable(fixture, "Run lake build beam-lake-helper-client-fixture first.")
    separate_from_lake_cache(fixture.parent)
    prefixes = (
        [path.resolve() for path in args.lean_prefix]
        if args.lean_prefix
        else [require_pinned_sdk(REPO / "lean-toolchain")]
    )
    for prefix in prefixes:
        require_executable(prefix / "bin" / ("lean" + suffix), "Supply a complete SDK via --lean-prefix.")

    def check(root):
        require_fixture_filesystem(root)
        env = prepare_execution_environment(root / "test-env")
        trace = root / "trace"
        check_target_lake_reads_trace(fixture, trace, env, prefixes)

    if args.keep:
        args.keep.mkdir(parents=True, exist_ok=False)
        check(args.keep.resolve())
    else:
        with tempfile.TemporaryDirectory(prefix="beam-save-trace-format-") as root:
            check(Path(root).resolve())


if __name__ == "__main__":
    main()
