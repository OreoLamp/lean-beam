#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""A save under `lake env` keeps the inherited search path from changing the trusted import basis.

The save-import refusal matrix lives in `beam-fast-test --filter broker.save-import`; this case
stays here because the broker inherits `LEAN_PATH` from its process environment."""

import argparse
import os
import shutil
import sys
import tempfile
from pathlib import Path

from beam_test.host_skips import require_loopback
from beam_test.installed_project import InstalledProject, load_target
from beam_test.test_env import prepare_legacy_python

REPO = Path(__file__).resolve().parent.parent


def trusted(case, module):
    case.lake_run("build", "--no-build", module)


def inherited_search_path(case):
    case.project(
        {
            "W.lean": "import W.B\n",
            "W/A.lean": "def a : Nat := 1\n",
            "W/B.lean": "import W.A\n\ntheorem ta : a = 1 := rfl\n",
        }
    )
    # As under `lake env lean-beam serve`: Lake prepends the same library directory again.
    with case.owner(LEAN_PATH=str(case.root / ".lake/build/lib/lean")):
        case.ok("save", "W/B.lean")
        case.ok("refresh", "W/B.lean")
        case.ok("save", "W/B.lean")
        trusted(case, "W.B")


CASES = [inherited_search_path]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--installation", type=Path, default=os.environ.get("BEAM_TEST_INSTALLATION"))
    parser.add_argument("--toolchain", default=(REPO / "lean-toolchain").read_text().strip())
    parser.add_argument("--keep", action="store_true", help="keep the temporary projects")
    args = parser.parse_args()
    installation, target = load_target(args.installation, args.toolchain, ["bin/lean-beam"])
    require_loopback()
    base = Path(tempfile.mkdtemp(prefix="beam-save-import-basis-")).resolve()
    try:
        for case in CASES:
            print(f"save import basis: {case.__name__}", flush=True)
            case(InstalledProject(base / case.__name__, installation, installation / target["lean"], args.toolchain))
    finally:
        if args.keep:
            print(f"kept {base}", file=sys.stderr)
        else:
            shutil.rmtree(base, ignore_errors=True)


if __name__ == "__main__":
    prepare_legacy_python()
    main()
