# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Poll for a condition that another process or thread establishes."""

import time


def wait_until(predicate, label, *, timeout, interval=0.02, evidence=None):
    """Return the first truthy value of `predicate()`, polling every `interval` seconds.

    `predicate` may raise to fail early, for example when the process it waits on has exited.
    After `timeout` seconds this raises `AssertionError` naming `label` and, when given, the
    value of `evidence()`.
    """
    deadline = time.monotonic() + timeout
    while not (value := predicate()):
        if time.monotonic() >= deadline:
            detail = "" if evidence is None else f": {evidence()!r}"
            raise AssertionError(f"timed out after {timeout}s waiting for {label}{detail}")
        time.sleep(interval)
    return value
