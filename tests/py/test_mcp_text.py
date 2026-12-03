# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check the narrow rendered MCP header and section reader against literal text."""

import pytest
from beam_test.mcp_text import parse_tool_text

pytestmark = pytest.mark.unit


@pytest.mark.parametrize(
    ("text", "version", "fields"),
    [
        ("v0\nitems: 2", 0, {"items": "2"}),
        ("version: 123\n_raw: true", None, {"version": "123", "_raw": "true"}),
        (
            "error: invalidParams\ncode: stale\nsave_ready: false\nsaveReady: true",
            None,
            {"error": "invalidParams", "code": "stale", "save_ready": "false", "saveReady": "true"},
        ),
        ("message:   indented\u2028next", None, {"message": "  indented\u2028next"}),
        ("message:\n  first\n\n    second\nreason: error", None, {"message": "first\n\n  second", "reason": "error"}),
        ("message: first\n  second", None, {"message": "first\nsecond"}),
        ("v1\n[goals]\nstate: text", 1, {}),
        ("[goals]\nstate: text", None, {}),
    ],
)
def test_headers_preserve_named_values_without_coercion(text, version, fields):
    parsed = parse_tool_text(text)
    assert parsed.version == version
    assert parsed.fields == fields
    assert parsed.text == text


@pytest.mark.parametrize(
    ("text", "problem"),
    [
        ("v١", "invalid MCP header line"),
        ("v1\nv2", "invalid MCP header line"),
        ("v1\nversion: 1", "duplicate MCP header field 'version'"),
        ("count: 1\ncount: 2", "duplicate MCP header field 'count'"),
        (" count: 1", "invalid MCP header line"),
        ("count:1", "invalid MCP header line"),
        ("v1\n  orphan", "invalid MCP header line"),
        ("message:\nreason: error", "has no value or continuation"),
    ],
)
def test_headers_reject_ambiguous_framing(text, problem):
    with pytest.raises(ValueError, match=problem):
        parse_tool_text(text)


def test_section_matches_a_heading_and_keeps_body_opaque():
    text = "v1\n\n[messages]\n  [sorries]\nSee [goals]\n\n[goals]\nstate: True\u2028still text"
    parsed = parse_tool_text(text)
    assert parsed.section("messages") == "  [sorries]\nSee [goals]"
    assert parsed.section("sorries") is None
    assert parsed.section("goals") == "state: True\u2028still text"


@pytest.mark.parametrize("value", ["false", "١", "²", "-1", "1.0", " 1", "1 "])
def test_natural_fields_reject_non_ascii_naturals(value):
    with pytest.raises(AssertionError, match="expected ASCII natural number in items"):
        parse_tool_text(f"items: {value}").natural("items")


def test_typed_fields_distinguish_absence_and_false_values():
    output = parse_tool_text("items: 0\nsave_ready: false\nrefreshed: 0")
    assert output.natural("items") == 0
    assert output.natural("goals") is None
    assert output.flag("save_ready") is False
    assert output.flag("closed") is None
    with pytest.raises(AssertionError, match="expected boolean in refreshed"):
        output.flag("refreshed")


@pytest.mark.parametrize(
    ("text", "updates"),
    [
        ("v4", None),
        ("progress: incomplete (updates=0)", 0),
        ("progress: incomplete (updates=2, range=1..4)", 2),
        ("progress: incomplete (updates=2, range=..4)", 2),
        ("progress: incomplete (updates=2, range=1..)", 2),
    ],
)
def test_progress_updates(text, updates):
    assert parse_tool_text(text).progress_updates() == updates


@pytest.mark.parametrize(
    "value",
    [
        "null",
        "incomplete (updates=١)",
        "incomplete (updates=0",
        "incomplete (updates=0) junk",
        "incomplete (updates=2, range=..)",
        "incomplete (updates=2, range=3..2)",
    ],
)
def test_progress_rejects_malformed_optional_values(value):
    with pytest.raises(AssertionError, match="invalid progress header"):
        parse_tool_text(f"progress: {value}").progress_updates()
