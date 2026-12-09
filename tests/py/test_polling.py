# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import pytest
from beam_test.polling import wait_until

pytestmark = pytest.mark.unit


def test_wait_until_returns_the_first_truthy_value():
    values = iter([None, 0, "", "ready", "later"])
    assert wait_until(lambda: next(values), "a value", timeout=5, interval=0) == "ready"


def test_wait_until_names_its_label_and_evidence_on_timeout():
    with pytest.raises(AssertionError, match=r"timed out after 0\.05s waiting for the marker: \['seen'\]"):
        wait_until(lambda: False, "the marker", timeout=0.05, interval=0.01, evidence=lambda: ["seen"])


def test_a_failing_predicate_ends_the_wait_at_once():
    def exited():
        raise AssertionError("process exited")

    with pytest.raises(AssertionError, match=r"^process exited$"):
        wait_until(exited, "readiness", timeout=60)
