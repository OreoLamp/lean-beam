# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Importable helpers for Beam's Python test harness.

`uv` installs this package from `tests/beam_test`, so pytest modules import it directly. Legacy
scripts launched with a plain `python3` reach it by putting `tests/` on `sys.path`. Keep these
modules free of import-time side effects and compatible with the oldest Python that CI uses for
those scripts.
"""

from pathlib import Path

# The checkout this package belongs to: `uv` installs it editable, so `__file__` stays in place.
REPO_ROOT = Path(__file__).resolve().parents[2]
