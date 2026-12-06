# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Finite broker TCP frames under one deadline per connection exchange."""

import json
import socket
from contextlib import contextmanager
from time import monotonic

from .json_wire import decode_json

# Beam/Broker/Transport.lean bounds the decimal bytes before LF and the UTF-8 body.
_MAX_HEADER_BYTES = 20
_MAX_BODY_BYTES = 16 * 1024 * 1024


def encode_frame(message):
    """Encode one broker frame: the UTF-8 body's decimal byte length, LF, then the body."""
    body = json.dumps(message, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode("utf-8")
    if len(body) > _MAX_BODY_BYTES:
        raise ValueError(f"broker body exceeds {_MAX_BODY_BYTES} bytes")
    return str(len(body)).encode("ascii") + b"\n" + body


class BrokerConnection:
    def __init__(self, sock, deadline):
        self._socket = sock
        self._deadline = deadline

    @classmethod
    @contextmanager
    def open(cls, port, *, timeout):
        deadline = monotonic() + timeout
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
            connection = cls(sock, deadline)
            connection._io("connect", sock.connect, ("127.0.0.1", port))
            yield connection

    def _io(self, phase, operation, argument):
        remaining = self._deadline - monotonic()
        if remaining <= 0:
            raise TimeoutError(f"broker deadline expired during {phase}")
        self._socket.settimeout(remaining)
        try:
            result = operation(argument)
        except TimeoutError as error:
            raise TimeoutError(f"broker deadline expired during {phase}") from error
        if monotonic() >= self._deadline:
            raise TimeoutError(f"broker deadline expired during {phase}")
        return result

    def write(self, message):
        self.write_bytes(encode_frame(message))

    def write_bytes(self, data):
        """Write deliberate raw input, such as a fixture's invalid length header."""
        self._io("write", self._socket.sendall, data)

    def read(self):
        header = bytearray()
        while True:
            byte = self._io("header", self._socket.recv, 1)
            if byte == b"\n":
                break
            if not byte:
                where = "in the broker frame header" if header else "before the broker frame header"
                raise EOFError(f"EOF {where}")
            if len(header) == _MAX_HEADER_BYTES:
                raise ValueError(f"broker frame header exceeds {_MAX_HEADER_BYTES} bytes")
            header.extend(byte)
        if not header.isdigit():
            raise ValueError(f"invalid broker frame length: {bytes(header)!r}")
        size = int(header)
        if size > _MAX_BODY_BYTES:
            raise ValueError(f"broker body exceeds {_MAX_BODY_BYTES} bytes")
        body = bytearray()
        while len(body) < size:
            chunk = self._io("body", self._socket.recv, size - len(body))
            if not chunk:
                raise EOFError(f"EOF in the broker frame body ({len(body)} of {size} bytes)")
            body.extend(chunk)
        return decode_json(body)

    def require_eof(self):
        """Require a clean close after the final frame within the exchange deadline."""
        if self._io("final EOF", self._socket.recv, 1):
            raise ValueError("unexpected bytes after the final broker frame")
