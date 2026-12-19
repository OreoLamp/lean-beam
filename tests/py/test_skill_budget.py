# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Keep the always-loaded skill body small; detail belongs in its on-demand references."""

from beam_test import REPO_ROOT

SKILL_DIR = REPO_ROOT / "skills" / "lean-beam"
SKILL = SKILL_DIR / "SKILL.md"
# Agents load the whole body whenever the skill triggers. Raising this needs a reason; prefer
# moving detail into skills/lean-beam/references/ instead.
SKILL_BUDGET_BYTES = 10_500


def test_skill_body_stays_within_byte_budget():
    size = len(SKILL.read_bytes())
    assert size <= SKILL_BUDGET_BYTES, (
        f"{SKILL.relative_to(REPO_ROOT)} is {size} bytes, over its {SKILL_BUDGET_BYTES}-byte budget; "
        "move detail into skills/lean-beam/references/"
    )
