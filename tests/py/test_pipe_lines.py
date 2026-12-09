# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check framing and buffer ownership independently of Lean and MCP routing."""

import os
import time
from contextlib import contextmanager
from unittest import mock

import pytest
from beam_test.pipe_lines import PipeLineReader

pytestmark = pytest.mark.unit


@contextmanager
def pipe():
    incoming, outgoing = os.pipe()
    with os.fdopen(incoming, "rb", buffering=0) as stream:
        try:
            yield PipeLineReader(stream), outgoing
        finally:
            os.close(outgoing)


def test_continuous_and_deadline_reads_share_buffer():
    with pipe() as (reader, writer):
        os.write(writer, b"first\nsecond\nthird\n")
        with mock.patch("beam_test.pipe_lines.select.select", return_value=([reader.stream], [], [])):
            assert reader.read_line(deadline=time.monotonic() + 5) == b"first\n"
        # A new consumer must inherit read-ahead, rather than wait for new pipe bytes.
        with mock.patch("beam_test.pipe_lines.os.read", side_effect=AssertionError("unexpected OS read")):
            assert reader.read_line() == b"second\n"
            assert reader.read_line(deadline=time.monotonic() + 5) == b"third\n"


def test_an_expired_deadline_still_returns_a_buffered_line():
    """Only waiting is bounded: a complete buffered line is never reported as a timeout."""
    with pipe() as (reader, writer):
        os.write(writer, b"first\nsecond\n")
        assert reader.read_line() == b"first\n"
        assert reader.read_line(deadline=time.monotonic() - 1) == b"second\n"
        with pytest.raises(TimeoutError):
            reader.read_line(deadline=time.monotonic() - 1)


@pytest.mark.skipif(os.name != "posix", reason="deadline pipe readiness is POSIX-only")
def test_incomplete_line_survives_timeout():
    with pipe() as (reader, writer):
        os.write(writer, b"partial")
        with pytest.raises(TimeoutError):
            reader.read_line(deadline=time.monotonic() + 0.02)
        os.write(writer, b" tail\n")
        assert reader.read_line(deadline=time.monotonic() + 5) == b"partial tail\n"


def test_split_utf8_is_only_decoded_after_framing():
    with pipe() as (reader, _):
        chunks = ["λ".encode()[:1], "λ".encode()[1:] + b"\n"]
        with mock.patch("beam_test.pipe_lines.os.read", side_effect=chunks):
            assert reader.read_line().decode("utf-8") == "λ\n"


def test_eof_returns_unterminated_tail_once():
    with pipe() as (reader, _), mock.patch("beam_test.pipe_lines.os.read", side_effect=[b"first\ntail", b""]):
        assert reader.read_line() == b"first\n"
        assert reader.read_line() == b"tail"
        assert reader.read_line() == b""
        assert reader.read_line() == b""
