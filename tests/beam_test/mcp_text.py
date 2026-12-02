# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Minimal MCP single-text-block envelope validator and header reader for integration tests.

Format details (TSV tables, sections, diagnostics, profiles, code-action edits) are owned by
`Beam/Mcp/Render.lean` and tested literally in `tests/lean/BeamTest/Mcp/RenderTest.lean`.
"""

import re

_VERSION_RE = re.compile(r"^v(\d+)$")


def parse_scalar(value: str):
    if value == "true":
        return True
    if value == "false":
        return False
    if value.isdigit():
        return int(value)
    return value


def extract_tool_text(result: dict, label: str = "tool result", *, expected_error=False) -> str:
    """Validate the Beam single-text-block MCP envelope and return content[0].text."""
    if not isinstance(result, dict):
        raise AssertionError(f"{label} expected a tool result object: {result}")
    if "structuredContent" in result:
        raise AssertionError(f"{label} should omit duplicate structuredContent: {result}")
    if result.get("isError") is not expected_error:
        raise AssertionError(f"{label} expected isError={expected_error}: {result}")
    content = result.get("content")
    if not isinstance(content, list) or len(content) != 1:
        raise AssertionError(f"{label} expected single content block: {result}")
    block = content[0]
    if not isinstance(block, dict) or block.get("type") != "text" or not isinstance(block.get("text"), str):
        raise AssertionError(f"{label} content[0] is not a text block: {result}")
    return block["text"]


def parse_headers(text: str) -> dict:
    """Read the leading `v<N>` and `key: value` header lines up to the first blank line."""
    lines = text.splitlines()
    idx = 0
    headers: dict = {}
    if lines and (m := _VERSION_RE.match(lines[0])):
        headers["version"] = int(m.group(1))
        idx = 1
    while idx < len(lines) and lines[idx] != "":
        line = lines[idx]
        if line.startswith("  ") and headers:
            last_key = next(reversed(headers))
            headers[last_key] = f"{headers[last_key]}\n{line[2:]}"
        elif ":" in line:
            key, _, rest = line.partition(":")
            headers[key.strip()] = parse_scalar(rest.lstrip(" "))
        idx += 1
    return headers
