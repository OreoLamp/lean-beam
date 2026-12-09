# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Validate the MCP text envelope and read headers and section boundaries for test assertions.

Section bodies stay opaque. The Lean renderer and its tests own their formats.
"""

import re
from collections.abc import Mapping
from dataclasses import dataclass
from types import MappingProxyType

_ASCII_NAT = re.compile(r"[0-9]+")
_VERSION = re.compile(r"v([0-9]+)")
_FIELD = re.compile(r"([a-zA-Z_][a-zA-Z_0-9]*):(?: (.*))?")
_SECTION = re.compile(r"^\[([a-z][a-z_0-9]*)\](?:\n|$)", re.MULTILINE)
_PROGRESS = re.compile(r"incomplete \(updates=([0-9]+)(?:, range=([0-9]*)\.\.([0-9]*))?\)")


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


@dataclass(frozen=True)
class ToolText:
    text: str
    version: int | None
    fields: Mapping[str, str]
    _body_start: int

    def field(self, name: str) -> str | None:
        return self.fields.get(name)

    def natural(self, name: str) -> int | None:
        value = self.field(name)
        if value is None:
            return None
        if not _ASCII_NAT.fullmatch(value):
            raise AssertionError(f"expected ASCII natural number in {name}, got {value!r}")
        return int(value)

    def flag(self, name: str) -> bool | None:
        value = self.field(name)
        if value is None:
            return None
        if value not in ("true", "false"):
            raise AssertionError(f"expected boolean in {name}, got {value!r}")
        return value == "true"

    def progress_updates(self) -> int | None:
        value = self.field("progress")
        if value is None:
            return None
        match = _PROGRESS.fullmatch(value)
        if match is None or match.groups()[1:] == ("", ""):
            raise AssertionError(f"invalid progress header: {value!r}")
        updates, first, last = match.groups()
        start = int(first) if first else None
        end = int(last) if last else None
        if start == 0 or end == 0 or (start is not None and end is not None and start > end):
            raise AssertionError(f"invalid progress header: {value!r}")
        return int(updates)

    def section(self, name: str) -> str | None:
        """Return the lines following an exact heading, up to the next heading."""
        headings = _SECTION.finditer(self.text, self._body_start)
        for heading in headings:
            if heading[1] == name:
                following = next(headings, None)
                if following is None:
                    return self.text[heading.end() :]
                body = self.text[heading.end() : following.start()]
                return body.removesuffix("\n\n") if body.endswith("\n\n") else body.removesuffix("\n")
        return None


def parse_tool_text(text: str) -> ToolText:
    lines = text.split("\n")
    prefix = _VERSION.fullmatch(lines[0])
    index = 1 if prefix else 0
    version = int(prefix[1]) if prefix else None
    fields: dict[str, str] = {}
    while index < len(lines):
        line = lines[index]
        if not line or _SECTION.fullmatch(line):
            break
        field = _FIELD.fullmatch(line)
        if field is None:
            raise ValueError(f"invalid MCP header line: {line!r}")
        name, first = field.groups()
        if name in fields or (name == "version" and prefix):
            raise ValueError(f"duplicate MCP header field {name!r}")
        index += 1
        parts = [] if first is None else [first]
        while index < len(lines):
            continuation = index
            while continuation < len(lines) and not lines[continuation]:
                continuation += 1
            if continuation == len(lines) or not lines[continuation].startswith("  "):
                break
            parts.extend(lines[index:continuation])
            parts.append(lines[continuation][2:])
            index = continuation + 1
        if not parts:
            raise ValueError(f"MCP header field {name!r} has no value or continuation")
        fields[name] = "\n".join(parts)
    body_start = sum(len(line) + 1 for line in lines[:index])
    return ToolText(text, version, MappingProxyType(fields), body_start)


def tool_payload(result, label="tool result", *, expected_error=False) -> ToolText:
    """Validate the envelope and parse its text."""
    return parse_tool_text(extract_tool_text(result, label, expected_error=expected_error))
