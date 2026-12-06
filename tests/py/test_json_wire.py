# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import pytest
from beam_test.json_wire import decode_matching_json

pytestmark = pytest.mark.unit


def test_format_comparison_accepts_whitespace_and_complete_utf8():
    compact = '{"label":"α","entries":[1,true]}\n'.encode()
    pretty = '{\n  "label": "α",\n  "entries": [1, true]\n}\n'.encode()
    assert decode_matching_json(compact, pretty) == {"label": "α", "entries": [1, True]}


@pytest.mark.parametrize(
    ("compact", "pretty", "problem"),
    [
        (b'{"n":1,"n":2}', b'{"n":1,"n":2}', "duplicate JSON member"),
        (b'{"n":2}', b'{"n":1,"n":2}', "duplicate JSON member"),
        (b'{"n":1}\n{}', b'{"n":1}', "Extra data"),
        (b'{"v":[{"n":1}]}', b'{"v":[{"n":true}]}', "differ in values, types, or member order"),
        (b'{"v":[{"n":1}]}', b'{"v":[{"n":1.0}]}', "differ in values, types, or member order"),
        (b'{"v":{"a":1,"b":2}}', b'{"v":{"b":2,"a":1}}', "differ in values, types, or member order"),
        (b'{"v":[1,2]}', b'{"v":[2,1]}', "differ in values, types, or member order"),
        (b'{"v":[1]}', b'{"v":[1,2]}', "differ in values, types, or member order"),
        (b'{"v":{"n":1}}', b'{"v":[["n",1]]}', "differ in values, types, or member order"),
    ],
)
def test_format_comparison_rejects_wire_changes(compact, pretty, problem):
    with pytest.raises(ValueError, match=problem):
        decode_matching_json(compact, pretty)
