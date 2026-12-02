# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Decode JSON wire data with unambiguous object members and standard literals."""

import json


def _reject_constant(token):
    raise ValueError(f"non-JSON constant {token}")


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
        parse_constant=_reject_constant,
        object_pairs_hook=_unique_members,
    )


def decode_frame(line):
    if not line.endswith(b"\n"):
        raise ValueError("unterminated JSON frame")
    return decode_json(line)


def encode_frame(message):
    return (json.dumps(message, separators=(",", ":"), allow_nan=False) + "\n").encode("utf-8")


def same_json_scalar(actual, expected):
    return type(actual) is type(expected) and actual == expected
