# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""A small stdio JSON-RPC client for the process and installed MCP cases.

`Client` sends requests and notifications, reads a response by ID within a deadline, collects
notifications, closes stdin, and checks the exit status and stderr. Callers assert response text as
literals, or read one `name: value` header line with `field`; the text envelope's grammar is owned
by the Lean `mcp.render.*` cases.
"""

from __future__ import annotations

import json
import re
import subprocess
import threading
import time
from pathlib import Path

from .json_wire import decode_frame, encode_frame
from .pipe_lines import PipeLineReader
from .processes import Owned

LEGACY_PROTOCOL_VERSION = "2025-11-25"
MODERN_PROTOCOL_VERSION = "2026-07-28"
# A frame larger than this is a product fault, not a message to buffer.
_FRAME_BYTES = 16 * 1024 * 1024


def _envelope(message):
    """`message` as a notification or request (it has a method) or a response (it has none):
    whatever JSON-RPC 2.0 does not allow for its kind raises `ValueError`."""
    if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
        raise ValueError(f"not a JSON-RPC 2.0 object: {message!r}")
    if "method" in message:
        if not isinstance(message["method"], str) or "result" in message or "error" in message:
            raise ValueError(f"a notification or request has a string method and no result or error: {message!r}")
        if "id" in message:
            _key(message["id"])
        return message
    _key(message.get("id"))
    if ("result" in message) == ("error" in message):
        raise ValueError(f"a response holds exactly one of result and error: {message!r}")
    if "error" in message:
        error = message["error"]
        if (
            not isinstance(error, dict)
            or type(error.get("code")) is not int
            or not isinstance(error.get("message"), str)
        ):
            raise ValueError(f"an error response has an integer code and a string message: {message!r}")
    return message


def _key(request_id):
    """Responses are matched on the exact wire value: `1` and `"1"` are different IDs. A malformed
    ID raises `ValueError`, which the stdout reader records as its error."""
    if type(request_id) not in (str, int):
        raise ValueError(f"MCP request ID must be a string or integer, got {request_id!r}")
    return json.dumps(request_id)


class Client:
    """One MCP server process over stdio, owned until `close` (or the `with` block) ends."""

    def __init__(self, command, *, cwd, env, timeout, label="mcp", allow_stderr=False):
        self.label = label
        self.timeout = timeout
        self.allow_stderr = allow_stderr
        self._changed = threading.Condition()
        self._write = threading.Lock()
        self._responses: dict[str, dict] = {}
        self._unanswered: set[str] = set()
        self._notifications: list[dict] = []
        self._stderr: list[str] = []
        self._eof = False
        self._error: str | None = None
        self._next_id = 0
        pipes = {"stdin": subprocess.PIPE, "stdout": subprocess.PIPE, "stderr": subprocess.PIPE}
        self.proc = Owned(command, cwd=cwd, env=env, bufsize=0, **pipes)
        self._readers = [
            threading.Thread(target=self._read_stdout, daemon=True),
            threading.Thread(target=self._read_stderr, daemon=True),
        ]
        for reader in self._readers:
            reader.start()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def _read_stdout(self):
        lines = PipeLineReader(self.proc.stdout, max_bytes=_FRAME_BYTES)
        try:
            while line := lines.read_line():
                message = _envelope(decode_frame(line))
                with self._changed:
                    if "method" in message:
                        self._notifications.append(message)
                    else:
                        key = _key(message["id"])
                        if key not in self._unanswered or key in self._responses:
                            raise ValueError(f"response to no outstanding request: {message!r}")
                        self._responses[key] = message
                    self._changed.notify_all()
        except (OSError, ValueError) as error:
            with self._changed:
                self._error = f"stdout: {error}"
        finally:
            with self._changed:
                self._eof = True
                self._changed.notify_all()

    def _read_stderr(self):
        try:
            for line in iter(self.proc.stderr.readline, b""):
                with self._changed:
                    self._stderr.append(line.decode("utf-8", "replace").rstrip("\n"))
        except (OSError, ValueError) as error:
            with self._changed:
                self._error = self._error or f"stderr: {error}"

    @property
    def notifications(self):
        with self._changed:
            return list(self._notifications)

    @property
    def stderr(self):
        with self._changed:
            return "\n".join(self._stderr)

    def context(self):
        """What a failure message needs: the process state, recent notifications and stderr."""
        with self._changed:
            recent = [json.dumps(notification)[:300] for notification in self._notifications[-5:]]
            waiting = sorted(self._unanswered - self._responses.keys())
            return "\n".join(
                [
                    f"{self.label}: pid {self.proc.pid}, exit {self.proc.poll()}, stdout EOF {self._eof}",
                    f"unanswered requests: {waiting}, reader error: {self._error}",
                    "recent notifications:",
                    *recent,
                    "stderr tail:",
                    *self._stderr[-20:],
                ]
            )

    def _send(self, message):
        with self._write:
            self.proc.stdin.write(encode_frame(message))
            self.proc.stdin.flush()

    def send_request(self, method, params=None, *, request_id=None):
        """Send a request and return its ID; read its response with `read_response`."""
        with self._changed:
            if request_id is None:
                self._next_id += 1
                request_id = self._next_id
            key = _key(request_id)
            if key in self._unanswered:
                raise AssertionError(f"request ID {request_id!r} was already used")
            self._unanswered.add(key)
        message = {"jsonrpc": "2.0", "id": request_id, "method": method}
        self._send(message if params is None else {**message, "params": params})
        return request_id

    def notify(self, method, params=None):
        message = {"jsonrpc": "2.0", "method": method}
        self._send(message if params is None else {**message, "params": params})

    def response_ready(self, request_id):
        with self._changed:
            return _key(request_id) in self._responses

    def wait_for(self, ready, *, label, timeout=None):
        """Wait until `ready()` holds; it may read `notifications`. Fails at the deadline or at EOF."""
        deadline = time.monotonic() + (self.timeout if timeout is None else timeout)
        with self._changed:
            while not ready():
                if self._error or self._eof:
                    raise AssertionError(f"{label}: stdout ended first\n{self.context()}")
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise AssertionError(f"{label}: not within the deadline\n{self.context()}")
                self._changed.wait(remaining)

    def read_response(self, request_id, *, timeout=None):
        key = _key(request_id)
        self.wait_for(lambda: key in self._responses, label=f"response to {request_id!r}", timeout=timeout)
        with self._changed:
            self._unanswered.discard(key)
            return self._responses.pop(key)

    def request(self, method, params=None, *, request_id=None, timeout=None):
        return self.read_response(self.send_request(method, params, request_id=request_id), timeout=timeout)

    def close_input(self):
        with self._write:
            self.proc.stdin.close()

    def finish(self, *, timeout=None, unanswered=()):
        """End an ordinary exchange: close stdin, require a clean exit, every request answered and
        read (except `unanswered`), and no stderr unless the client allows it."""
        self.close_input()
        deadline = time.monotonic() + (self.timeout if timeout is None else timeout)
        try:
            status = self.proc.wait(timeout=deadline - time.monotonic())
        except subprocess.TimeoutExpired:
            raise AssertionError(f"no exit after EOF\n{self.context()}") from None
        # Both pipes end with the server, unless a process it left behind still holds one.
        for reader in self._readers:
            reader.join(timeout=max(0.0, deadline - time.monotonic()))
        context = self.context()
        assert not any(reader.is_alive() for reader in self._readers), f"output still open after exit\n{context}"
        assert status == 0 and not self._error, context
        with self._changed:
            assert not self._responses, f"unread responses: {sorted(self._responses)}\n{context}"
            assert self._unanswered == {_key(request_id) for request_id in unanswered}, context
            assert self.allow_stderr or not self._stderr, context

    def close(self):
        """Kill whatever still runs; `finish` is what checks an exchange."""
        self.proc.close()
        for reader in self._readers:
            reader.join(timeout=10)


def with_modern_metadata(params=None, *, log_level=None):
    """`params` with the per-request metadata of the modern protocol family."""
    meta = {
        "io.modelcontextprotocol/protocolVersion": MODERN_PROTOCOL_VERSION,
        "io.modelcontextprotocol/clientCapabilities": {},
        "io.modelcontextprotocol/clientInfo": {"name": "lean-beam-mcp-test", "version": "0"},
    }
    if log_level is not None:
        meta["io.modelcontextprotocol/logLevel"] = log_level
    return {**(params or {}), "_meta": meta}


def modern_request(client, method, params=None, *, log_level=None):
    return client.request(method, with_modern_metadata(params, log_level=log_level))


def initialize(client):
    """Open a legacy-family session."""
    result = expect_result(
        client.request(
            "initialize",
            {
                "protocolVersion": LEGACY_PROTOCOL_VERSION,
                "capabilities": {},
                "clientInfo": {"name": "lean-beam-mcp-test", "version": "0"},
            },
        )
    )
    assert result.get("protocolVersion") == LEGACY_PROTOCOL_VERSION, result
    client.notify("notifications/initialized")


def expect_result(response):
    assert "result" in response, response
    return response["result"]


def expect_error(response, code):
    """The JSON-RPC error object of an error response with `code`."""
    error = response.get("error")
    assert isinstance(error, dict) and error.get("code") == code, response
    return error


def tool_text(result, *, error=False):
    """The single text block of a `tools/call` result whose `isError` is `error`."""
    content = result.get("content")
    assert result.get("isError", False) is error and isinstance(content, list) and len(content) == 1, (
        f"expected one text block with isError {error}: {result!r}"
    )
    assert content[0].get("type") == "text" and isinstance(content[0].get("text"), str), result
    return content[0]["text"]


def call_tool(client, name, arguments=None, *, error=False):
    """Call a tool in a legacy session and return its text."""
    params = {"name": name, **({"arguments": arguments} if arguments is not None else {})}
    return tool_text(expect_result(client.request("tools/call", params)), error=error)


_HEADING = re.compile(r"\[[a-z][a-z_0-9]*\]")


def version(text):
    """The document version on the text's `v<n>` first line, or None."""
    first = text.split("\n", 1)[0]
    return int(first[1:]) if re.fullmatch(r"v[0-9]+", first) else None


def field(text, name):
    """The value of header field `name`: its `name: value` line, plus any continuation lines
    (indented by two spaces, possibly with blank lines between), or None."""
    lines = text.split("\n")
    for index, line in enumerate(lines):
        # The header ends at a heading, or at a blank line that no continuation line follows.
        continued = index + 1 < len(lines) and lines[index + 1].startswith("  ")
        if _HEADING.fullmatch(line) or (not line and not continued):
            return None
        key, separator, value = line.partition(":")
        if key != name or not separator:
            continue
        parts = [value.removeprefix(" ")] if value else []
        for following in lines[index + 1 :]:
            if following.startswith("  ") or not following:
                parts.append(following[2:])
            else:
                break
        return "\n".join(parts).rstrip("\n")
    return None


def section(text, name):
    """The lines under the `[name]` heading, up to the next heading, or None."""
    lines = text.split("\n")
    if f"[{name}]" not in lines:
        return None
    start = lines.index(f"[{name}]") + 1
    end = next((i for i in range(start, len(lines)) if _HEADING.fullmatch(lines[i])), len(lines))
    return "\n".join(lines[start:end]).rstrip("\n")


def workspace(root):
    return {"root": str(Path(root).resolve())}


def on_workspace(root, arguments=None):
    """Tool arguments addressed to the workspace at `root`."""
    return {**(arguments or {}), "workspace": workspace(root)}
