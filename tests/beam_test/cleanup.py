# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Preserve an active failure while disposing of a test-owned resource."""

from contextlib import contextmanager


def run_cleanup(cleanup, primary=None):
    try:
        cleanup()
    except Exception as error:
        if primary is None:
            raise
        if error is not primary:
            primary.add_note(f"Cleanup also failed: {error}")


@contextmanager
def cleanup_on_exit(cleanup):
    try:
        yield
    except BaseException as error:
        run_cleanup(cleanup, error)
        raise
    else:
        cleanup()
