# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

from collections import deque
from unittest.mock import Mock, call

import pytest
from beam_test import broker_wire, standalone_broker
from beam_test.broker_wire import BrokerConnection

pytestmark = pytest.mark.unit


class Wire:
    """Supply raw TCP chunks, including reads that only partly consume a chunk."""

    def __init__(self, chunks):
        self.chunks = deque(chunks)
        self.settimeout = Mock()
        self.connect = Mock()
        self.sendall = Mock()

    def recv(self, size):
        if not self.chunks:
            return b""
        chunk = self.chunks.popleft()
        if len(chunk) > size:
            self.chunks.appendleft(chunk[size:])
        return chunk[:size]

    def __enter__(self):
        return self

    def __exit__(self, *_):
        pass


@pytest.fixture
def clock(monkeypatch):
    clock = Mock(return_value=10)
    monkeypatch.setattr(broker_wire, "monotonic", clock)
    return clock


def test_writer_uses_utf8_byte_length(clock):
    wire = Wire([])
    BrokerConnection(wire, deadline=15).write({"value": "α"})
    wire.sendall.assert_called_once_with(b'14\n{"value":"\xce\xb1"}')


def test_writer_refuses_oversized_body_before_sending(clock, monkeypatch):
    monkeypatch.setattr(broker_wire, "_MAX_BODY_BYTES", 5)
    wire = Wire([])
    with pytest.raises(ValueError, match="broker body exceeds 5 bytes"):
        BrokerConnection(wire, deadline=15).write({"large": "value"})
    wire.sendall.assert_not_called()


def test_reader_handles_split_concatenated_frames_and_exact_header_boundary(clock):
    wire = Wire([b"0000000000", b'0000000014\n{"value":"\xce', b'\xb1"}2\n{}'])
    connection = BrokerConnection(wire, deadline=15)
    assert connection.read() == {"value": "α"}
    assert connection.read() == {}
    connection.require_eof()


@pytest.mark.parametrize(
    ("data", "problem"),
    [
        (b"\n", "invalid broker frame length"),
        (b"+2\n{}", "invalid broker frame length"),
        (b"2\r\n{}", "invalid broker frame length"),
        (b"\xc2\xb2\n{}", "invalid broker frame length"),
        (b"000000000000000000002\n{}", "header exceeds 20 bytes"),
        (b"16777217\n", "body exceeds 16777216 bytes"),
        (b'13\n{"x":1,"x":2}', "duplicate JSON member"),
        (b'3\n"\xff"', "invalid start byte"),
    ],
)
def test_reader_rejects_malformed_frames(clock, data, problem):
    connection = BrokerConnection(Wire([data]), deadline=15)
    with pytest.raises(ValueError, match=problem):
        connection.read()


@pytest.mark.parametrize(
    ("data", "problem"),
    [
        (b"", "EOF before the broker frame header"),
        (b"1", "EOF in the broker frame header"),
        (b"2\n", r"EOF in the broker frame body \(0 of 2 bytes\)"),
        (b"2\n{", r"EOF in the broker frame body \(1 of 2 bytes\)"),
        (b"16777216\n", r"EOF in the broker frame body \(0 of 16777216 bytes\)"),
    ],
)
def test_mid_frame_eof_is_not_a_clean_close(clock, data, problem):
    connection = BrokerConnection(Wire([data]), deadline=15)
    with pytest.raises(EOFError, match=problem):
        connection.read()


@pytest.mark.parametrize("suffix", [b"x", b"2\n{}", b"2\n{"])
def test_any_suffix_after_the_final_frame_fails(clock, suffix):
    connection = BrokerConnection(Wire([b"2\n{}" + suffix]), deadline=15)
    assert connection.read() == {}
    with pytest.raises(ValueError, match="unexpected bytes after the final broker frame"):
        connection.require_eof()


def test_connect_write_and_incremental_reads_share_the_deadline(clock, monkeypatch):
    wire = Wire([b"2", b"\n", b"{", b"}", b"2", b"\n", b"{", b"}"])

    recv = wire.recv

    def read_tick(size):
        result = recv(size)
        assert result
        clock.return_value += 1
        return result

    wire.connect.side_effect = lambda _: setattr(clock, "return_value", 11)
    wire.sendall.side_effect = lambda _: setattr(clock, "return_value", 12)
    wire.recv = read_tick
    monkeypatch.setattr(broker_wire.socket, "socket", lambda *_: wire)
    with BrokerConnection.open(123, timeout=7) as connection:
        connection.write({})
        assert connection.read() == {}
        with pytest.raises(TimeoutError, match="broker deadline expired during header"):
            connection.read()
    assert wire.settimeout.call_args_list == [call(remaining) for remaining in (7, 6, 5, 4, 3, 2, 1)]


def test_standalone_exchange_preserves_explicit_workspace_and_absent_id(clock, monkeypatch):
    wire = Wire([b'34\n{"kind":"diagnostic","payload":{}}41\n{"kind":"response","payload":{"ok":true}}'])
    monkeypatch.setattr(broker_wire.socket, "socket", lambda *_: wire)
    assert standalone_broker.request(123, {"op": "sync_file", "workspaceId": "explicit"}, timeout=5) == {"ok": True}
    wire.sendall.assert_called_once_with(b'43\n{"op":"sync_file","workspaceId":"explicit"}')


@pytest.mark.parametrize(
    ("frame", "problem"),
    [
        (b'67\n{"kind":"response","payload":{"ok":true},"clientRequestId":"other"}', "wrong request ID"),
        (b'31\n{"kind":"mystery","payload":{}}', "unexpected broker stream event kind"),
        (b'34\n{"kind":"diagnostic","payload":[]}', "invalid broker stream event"),
        (b'34\n{"kind":"diagnostic","payload":{}}', "EOF before the broker frame header"),
    ],
)
def test_standalone_exchange_rejects_unowned_or_incomplete_events(clock, monkeypatch, frame, problem):
    wire = Wire([frame])
    monkeypatch.setattr(broker_wire.socket, "socket", lambda *_: wire)
    with pytest.raises((ValueError, EOFError), match=problem):
        standalone_broker.request(123, {"op": "sync_file"}, timeout=5)
