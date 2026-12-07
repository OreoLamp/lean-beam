# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Keep the always-loaded skill body small; detail belongs in its on-demand references."""

import re
from pathlib import Path

import pytest

pytestmark = pytest.mark.unit
REPO = Path(__file__).resolve().parents[2]
SKILL_DIR = REPO / "skills" / "lean-beam"
SKILL = SKILL_DIR / "SKILL.md"
# Agents load the whole body whenever the skill triggers. Raising this needs a reason; prefer
# moving detail into skills/lean-beam/references/ instead.
SKILL_BUDGET_BYTES = 10_500
REMOVED_MCP_TOOLS = {
    "beam_feedback_report",
    "beam_stats",
    "lean_close_save",
    "lean_code_action_resolve",
    "lean_document_symbols",
    "lean_refresh",
    "lean_release",
    "lean_run_at_handle",
    "lean_run_with",
    "lean_run_with_linear",
    "lean_signature_help",
    "lean_update",
    "lean_workspace_symbols",
}


def test_skill_body_stays_within_byte_budget():
    size = len(SKILL.read_bytes())
    assert size <= SKILL_BUDGET_BYTES, (
        f"{SKILL.relative_to(REPO)} is {size} bytes, over its {SKILL_BUDGET_BYTES}-byte budget; "
        "move detail into skills/lean-beam/references/"
    )


def test_skill_files_do_not_name_removed_mcp_tools():
    pattern = re.compile(r"\b(" + "|".join(sorted(REMOVED_MCP_TOOLS)) + r")\b")
    stale = []
    for path in sorted(SKILL_DIR.rglob("*.md")):
        text = path.read_text(encoding="utf-8")
        for lineno, line in enumerate(text.splitlines(), 1):
            for match in pattern.finditer(line):
                stale.append(f"{path.relative_to(REPO)}:{lineno}: removed MCP tool '{match.group(1)}'")
    assert stale == [], "Stale MCP tool names in skill files:\n" + "\n".join(stale)
