#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Compatibility CLI for shell and native test runners."""

from __future__ import annotations

import sys
from pathlib import Path

TESTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TESTS))

from beam_test.legacy import main  # noqa: E402 - needs the sys.path entry above

if __name__ == "__main__":
    sys.exit(main(["watchdog", *sys.argv[1:]]))
