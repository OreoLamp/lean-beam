# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Decode JSON wire data with unambiguous object members and standard literals."""

import json
import math


def _reject_constant(token):
    raise ValueError(f"non-JSON constant {token}")


def _finite_float(token):
    value = float(token)
    if not math.isfinite(value):
        raise ValueError(f"non-finite JSON number {token}")
    return value


def _unique_members(pairs):
    members = {}
    for key, value in pairs:
        if key in members:
            raise ValueError(f"duplicate JSON member {key!r}")
        members[key] = value
    return members


def decode_json(data):
    return json.loads(
        data.decode("utf-8"),
        parse_float=_finite_float,
        parse_constant=_reject_constant,
        object_pairs_hook=_unique_members,
    )


def decode_frame(line):
    """Decode a single LF-terminated JSON frame."""
    if not line.endswith(b"\n"):
        raise ValueError("unterminated JSON frame")
    if line.find(b"\n", 0, -1) != -1:
        raise ValueError("multiple lines in JSON frame")
    return decode_json(line)


def encode_frame(message):
    return (json.dumps(message, separators=(",", ":"), allow_nan=False) + "\n").encode("utf-8")


def same_json_scalar(actual, expected):
    return type(actual) is type(expected) and actual == expected


def _same_ordered_json(actual, expected):
    if type(actual) is dict:
        return (
            type(expected) is dict
            and len(actual) == len(expected)
            and all(
                key == other_key and _same_ordered_json(value, other_value)
                for (key, value), (other_key, other_value) in zip(actual.items(), expected.items(), strict=True)
            )
        )
    if type(actual) is list:
        return (
            type(expected) is list
            and len(actual) == len(expected)
            and all(_same_ordered_json(value, other_value) for value, other_value in zip(actual, expected, strict=True))
        )
    return same_json_scalar(actual, expected)


def decode_matching_json(compact, pretty):
    """Decode both outputs and require identical values, scalar types, and member order."""
    actual = decode_json(compact)
    expected = decode_json(pretty)
    if not _same_ordered_json(actual, expected):
        raise ValueError("compact and pretty JSON differ in values, types, or member order")
    return actual
