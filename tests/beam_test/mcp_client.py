# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Own the MCP subprocess and its line-oriented request/reply transport.

Callers choose the command, working directory, and environment. Successful
scenarios call finish to check the exchange. The context manager disposes of
the child, pipes, and owned environment even if the scenario fails.
The method encoder preserves supplied JSON values, including null.
"""

import collections
from contextlib import contextmanager
from dataclasses import dataclass
from enum import Enum
import json
import subprocess
import threading
import time

from .cleanup import run_cleanup
from .mcp_protocol import OMITTED, canonical_request_id, decode_mcp_frame, decode_tracked_message
from .pipe_lines import PipeLineReader


def compact_json(value, limit=700):
    if value is OMITTED:
        return "<omitted>"
    try:
        text = json.dumps(value, separators=(",", ":"), sort_keys=True)
    except TypeError:
        text = repr(value)
    if len(text) <= limit:
        return text
    return text[: limit - 3] + "..."


def request_label(method, params):
    label = method
    if method == "tools/call" and isinstance(params, dict):
        tool_name = params.get("name")
        if isinstance(tool_name, str):
            label = f"{method} {tool_name}"
        arguments = params.get("arguments")
        details = []
        if isinstance(arguments, dict):
            for key in ("path", "root", "mode"):
                if key in arguments:
                    details.append(f"{key}={compact_json(arguments[key], 80)}")
        meta = params.get("_meta")
        if isinstance(meta, dict) and "progressToken" in meta:
            details.append(f"progressToken={compact_json(meta['progressToken'], 80)}")
        if details:
            label = f"{label} ({', '.join(details)})"
    return label


def notification_summary(notification):
    method = notification.get("method")
    params = notification.get("params")
    if method == "notifications/progress" and isinstance(params, dict):
        return (
            f"{method} token={compact_json(params.get('progressToken'), 80)} "
            f"progress={compact_json(params.get('progress'), 40)} "
            f"message={compact_json(params.get('message'), 180)}"
        )
    if method == "notifications/message" and isinstance(params, dict):
        return (
            f"{method} level={compact_json(params.get('level'), 40)} "
            f"logger={compact_json(params.get('logger'), 80)} "
            f"data={compact_json(params.get('data'), 240)}"
        )
    return compact_json(notification, limit=300)


def encode_message(message):
    return (json.dumps(message, separators=(",", ":"), allow_nan=False) + "\n").encode("utf-8")


def _method_message(method, params, *, request_id=OMITTED):
    message = {"jsonrpc": "2.0", "method": method}
    if request_id is not OMITTED:
        message["id"] = request_id
    if params is not OMITTED:
        message["params"] = params
    return message


class _RequestState(Enum):
    NEVER_SENT = "never sent"
    CONSUMED = "already consumed"
    UNANSWERED = "intentionally unanswered"


@dataclass(slots=True)
class _PendingRequest:
    label: str
    params: object
    started: float
    response: dict | None = None


@dataclass(slots=True)
class _Send:
    data: bytes


class McpClient:
    def __init__(
        self,
        command,
        *,
        cwd,
        env,
        timeout,
        label="mcp-client",
        server_trace=False,
        drain_stdout=True,
        stdout_read_delay=0,
        shutdown_timeout=5,
        take_environment_cleanup=None,
    ):
        self.cwd = cwd
        self.timeout = timeout
        self.label = label
        self.server_trace = server_trace
        self._cleanup_environment = None
        self.state_changed = threading.Condition(threading.RLock())
        self._send = None
        self._input_closing = False
        self._input_done = False
        self._input_error = None
        self._disposing = False
        self._close_lock = threading.Lock()
        self._close_outcome = None
        self._next_id = 0
        self.server_requests = collections.deque(maxlen=20)
        self._requests: dict[str | int, _PendingRequest | _RequestState] = {}
        self._manual_stdout_active = False
        self.stdout_error = None
        self.stdout_eof = False
        self.stderr_error = None
        self.stderr_eof = False
        self.completed_requests = collections.deque(maxlen=20)
        self.notifications = []
        self.event_log = collections.deque(maxlen=80)
        self.started_at = time.monotonic()
        self.last_notification_at = None
        self.stderr_lines = collections.deque(maxlen=80)
        self.shutdown_timeout = shutdown_timeout
        self.stdout_read_delay = stdout_read_delay
        self.stdin_thread = None
        self.stdout_thread = None
        self.stderr_thread = None
        self.proc = subprocess.Popen(
            command, cwd=cwd, env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            bufsize=0,
        )
        try:
            if take_environment_cleanup is not None:
                self._cleanup_environment = take_environment_cleanup()
            self.stdout_lines = PipeLineReader(self.proc.stdout)
            self.stdin_thread = threading.Thread(target=self._write_stdin, daemon=True)
            self.stdin_thread.start()
            if drain_stdout:
                self.start_stdout_reader()
            self.stderr_thread = threading.Thread(target=self._drain_stderr, daemon=True)
            self.stderr_thread.start()
            self._record_event(f"process started pid={self.proc.pid}")
        except BaseException as error:
            run_cleanup(self.close, error)
            raise

    def __enter__(self):
        return self

    def __exit__(self, _kind, error, _traceback):
        run_cleanup(self.close, error)

    def start_stdout_reader(self):
        with self.state_changed:
            if self.stdout_thread is not None:
                raise RuntimeError("MCP stdout already has a background reader")
            if self._manual_stdout_active:
                raise RuntimeError("MCP stdout already has a manual reader")
            if self._disposing:
                raise RuntimeError("MCP client is being disposed")
            thread = threading.Thread(target=self._drain_stdout, daemon=True)
            thread.start()
            self.stdout_thread = thread

    def _drain_stdout(self):
        try:
            with self.proc.stdout:
                while line := self.stdout_lines.read_line():
                    if self.stdout_error is not None:
                        continue
                    if self.stdout_read_delay:
                        time.sleep(self.stdout_read_delay)
                    self._track_stdout_line(line)
            with self.state_changed:
                self.stdout_eof = True
                self.state_changed.notify_all()
        except Exception as error:
            self._record_stdout_error(error)

    def _record_stdout_error(self, error):
        with self.state_changed:
            if self.stdout_error is None:
                self.stdout_error = str(error)
            self.state_changed.notify_all()

    def _track_stdout_line(self, line):
        try:
            self._observe_stdout_line(line)
        except Exception as error:
            self._record_stdout_error(error)

    def _observe_stdout_line(self, line):
        message = decode_tracked_message(line)
        if "method" in message:
            if "id" in message:
                self.handle_server_request(message)
            with self.state_changed:
                self.last_notification_at = time.monotonic()
                self.notifications.append(message)
                self._record_event_locked(f"server notification: {notification_summary(message)}")
                self.state_changed.notify_all()
            return
        response_id = message["id"]
        with self.state_changed:
            pending = self._requests.get(response_id)
            if pending is None:
                raise RuntimeError(f"received response for unknown request id {response_id!r}: {message}")
            if pending is _RequestState.CONSUMED:
                raise RuntimeError(f"received duplicate response id {response_id!r}: {message}")
            if isinstance(pending, _RequestState):
                raise RuntimeError(f"received response for {pending.value} request id {response_id!r}: {message}")
            if pending.response is not None:
                raise RuntimeError(f"received duplicate response id {response_id!r}: {message}")
            pending.response = message
            self.state_changed.notify_all()

    @contextmanager
    def _stdout_reader(self, *, raw=False):
        with self.state_changed:
            manual = self.stdout_thread is None
            if raw and not manual:
                raise RuntimeError("MCP stdout already has a background reader")
            if self._manual_stdout_active:
                raise RuntimeError("MCP stdout already has a manual reader")
            if self._disposing:
                raise RuntimeError("MCP client is being disposed")
            if manual:
                self._manual_stdout_active = True
        try:
            yield manual
        finally:
            if manual:
                with self.state_changed:
                    self._manual_stdout_active = False
                    self.state_changed.notify_all()

    def read_raw_message(self, label, *, timeout=None):
        """Read one raw JSON frame without interpreting it as tracked traffic."""
        seconds = self.timeout if timeout is None else timeout
        with self._stdout_reader(raw=True):
            try:
                line = self.stdout_lines.read_line(deadline=time.monotonic() + seconds)
            except TimeoutError:
                raise RuntimeError(label + "\n" + self._diagnostic_context()) from None
        if not line:
            raise RuntimeError("MCP closed stdout: " + label + "\n" + self._diagnostic_context())
        return decode_mcp_frame(line)

    def _drain_stderr(self):
        try:
            with self.proc.stderr as stderr:
                reader = PipeLineReader(stderr)
                while line := reader.read_line():
                    try:
                        self.stderr_lines.append(line.decode("utf-8").removesuffix("\n").removesuffix("\r"))
                    except UnicodeDecodeError as error:
                        self._record_stderr_error(error)
            self.stderr_eof = True
        except Exception as error:
            self._record_stderr_error(error)

    def _record_stderr_error(self, error):
        with self.state_changed:
            if self.stderr_error is None:
                self.stderr_error = str(error)
            self.state_changed.notify_all()

    def _check_reader_errors(self):
        if self.stdout_error is not None:
            raise RuntimeError(f"failed reading lean-beam-mcp stdout: {self.stdout_error}")
        if self.stderr_error is not None:
            raise RuntimeError(f"failed reading lean-beam-mcp stderr: {self.stderr_error}")

    def _write_stdin(self):
        try:
            with self.proc.stdin as stdin:
                while True:
                    with self.state_changed:
                        self.state_changed.wait_for(lambda: self._send is not None or self._input_closing)
                        send = self._send
                        if send is None:
                            return
                    remaining = memoryview(send.data)
                    while remaining:
                        count = stdin.write(remaining)
                        if not count:
                            raise OSError("MCP stdin write made no progress")
                        remaining = remaining[count:]
                    with self.state_changed:
                        self._send = None
                        self.state_changed.notify_all()
        except Exception as error:
            with self.state_changed:
                if self._input_error is None:
                    self._input_error = f"writing MCP stdin failed; delivery is unconfirmed: {error}"
        finally:
            with self.state_changed:
                self._input_done = True
                self.state_changed.notify_all()

    def _record_event(self, label):
        with self.state_changed:
            self._record_event_locked(label)

    def _record_event_locked(self, label):
        self.event_log.append({"at": time.monotonic(), "label": label})

    def _active_pipes(self, deadline):
        active = []
        for name, thread in (
            ("stdin", self.stdin_thread), ("stdout", self.stdout_thread), ("stderr", self.stderr_thread),
        ):
            if thread is not None and thread.ident is not None:
                thread.join(timeout=max(0, deadline - time.monotonic()))
                if thread.is_alive():
                    active.append(name)
        with self.state_changed:
            while self._manual_stdout_active:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    active.append("stdout")
                    break
                self.state_changed.wait(remaining)
        return active

    def finish(self, *, timeout=None, expected_exit=0, unanswered=(), stdout_closed=False):
        """Settle an ordinary exchange, with explicit exceptions for deliberate wire faults."""
        seconds = self.shutdown_timeout if timeout is None else timeout
        deadline = time.monotonic() + seconds
        if stdout_closed:
            if not self.proc.stdout.closed or self.stdout_thread is not None:
                raise RuntimeError("expected stdout to have been closed explicitly without a background reader")
        elif self.stdout_thread is None:
            self.start_stdout_reader()
        self._close_input(deadline)
        try:
            status = self.proc.wait(timeout=max(0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            self._check_reader_errors()
            raise RuntimeError(
                f"timed out waiting {seconds:.1f}s for lean-beam-mcp to exit after EOF\n"
                f"{self._diagnostic_context()}"
            ) from None
        active = self._active_pipes(deadline)
        self._check_reader_errors()
        if active:
            raise RuntimeError(f"MCP pipe workers did not settle after exit: {', '.join(active)}")
        if not stdout_closed and not self.stdout_eof:
            raise RuntimeError("MCP stdout reader stopped without observing EOF")
        if not self.stderr_eof:
            raise RuntimeError("MCP stderr reader stopped without observing EOF")

        with self.state_changed:
            unresolved = set()
            unread = []
            for request_id, request in self._requests.items():
                if isinstance(request, _PendingRequest):
                    if request.response is None:
                        unresolved.add(request_id)
                    else:
                        unread.append(request_id)
                elif request is _RequestState.UNANSWERED:
                    unresolved.add(request_id)
            if unread:
                raise RuntimeError(f"unread MCP responses at finish: {unread}")
            expected = {canonical_request_id(request_id) for request_id in unanswered}
            if unresolved != expected:
                raise RuntimeError(
                    f"MCP requests still pending at finish: {unresolved}. "
                    f"Expected only these unanswered requests: {expected}"
                )
        if status != expected_exit:
            raise RuntimeError(
                f"lean-beam-mcp exited with code {status}, expected {expected_exit}\n"
                f"{self._diagnostic_context()}"
            )
        if not self.server_trace and self.stderr_lines:
            raise RuntimeError("lean-beam-mcp wrote unexpected stderr:\n" + "\n".join(self.stderr_lines))
        with self.state_changed:
            for request_id in expected:
                self._requests[request_id] = _RequestState.UNANSWERED

    def close(self):
        """Dispose even after a failed exchange. Retain the first disposal outcome."""
        with self._close_lock:
            if self._close_outcome is None:
                try:
                    self._dispose()
                except Exception as error:
                    self._close_outcome = error
                else:
                    self._close_outcome = True
            if self._close_outcome is not True:
                raise self._close_outcome

    def _dispose(self):
        with self.state_changed:
            self._disposing = True
            self._input_closing = True
            force = self._send is not None or self.stdin_thread is None or self.stdin_thread.ident is None
            self.state_changed.notify_all()

        problems = []
        try:
            if not force:
                try:
                    self.proc.wait(timeout=self.shutdown_timeout)
                except subprocess.TimeoutExpired:
                    force = True
            if force:
                if self.proc.poll() is None:
                    self.proc.kill()
                self.proc.wait(timeout=self.shutdown_timeout)
        except (OSError, subprocess.TimeoutExpired) as error:
            problems.append(f"could not confirm process exit: {error}")

        active = self._active_pipes(time.monotonic() + self.shutdown_timeout)
        if active:
            problems.append(f"pipe workers still active: {', '.join(active)}")
        for name in ("stdin", "stdout", "stderr"):
            if name not in active:
                try:
                    getattr(self.proc, name).close()
                except OSError as error:
                    problems.append(f"could not close {name}: {error}")
        if problems:
            raise RuntimeError(f"MCP cleanup unconfirmed for pid {self.proc.pid}: {'; '.join(problems)}")
        if self._cleanup_environment is not None:
            self._cleanup_environment()

    def send_message(self, message):
        """Send a JSON value without allocating or tracking an ID."""
        self.send_raw(encode_message(message))

    def send_raw(self, data):
        """Write literal bytes with the same deadline and disposal rules as tracked sends."""
        self._send_bytes(data)

    def _send_bytes(self, data, *, request_id=None, pending=None):
        if self.proc.poll() is not None:
            raise RuntimeError("lean-beam-mcp exited before request")
        deadline = time.monotonic() + self.timeout
        with self.state_changed:
            while self._send is not None and not self._input_closing and not self._input_done:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise RuntimeError("timed out waiting to write MCP stdin")
                self.state_changed.wait(remaining)
            if self._input_error is not None:
                raise RuntimeError(self._input_error)
            if self._input_closing or self._input_done:
                raise RuntimeError("MCP stdin is closing")
            send = _Send(data)
            if pending is not None:
                self._requests[request_id] = pending
                self._record_event_locked(f"request id {request_id}: {pending.label}")
            self._send = send
            self.state_changed.notify_all()
            while self._send is send and not self._disposing and not self._input_done:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    self._input_error = "timed out writing MCP stdin; delivery is unconfirmed"
                    self._input_closing = True
                    self.state_changed.notify_all()
                    break
                self.state_changed.wait(remaining)
            if self._send is not send:
                return
            if self._input_error is not None:
                raise RuntimeError(self._input_error)
            raise RuntimeError("MCP stdin write interrupted; delivery is unconfirmed")

    def handle_server_request(self, request):
        method = request.get("method")
        request_id = request.get("id")
        with self.state_changed:
            self._record_event_locked(f"server request id {request_id}: {method}")
            self.server_requests.append(
                {
                    "id": request_id,
                    "method": method,
                    "params": request.get("params"),
                    "received": time.monotonic(),
                }
            )
        raise RuntimeError(f"lean-beam-mcp emitted forbidden server request {method!r}: {request}")

    def _client_context(self):
        return "\n".join(
            [
                f"client label: {self.label}",
                f"working directory: {self.cwd}",
                f"process pid: {self.proc.pid}",
            ]
        )

    def _pending_requests_summary(self):
        now = time.monotonic()
        with self.state_changed:
            pending_requests = list(self._requests.items())
        lines = []
        for request_id, pending in pending_requests:
            if not isinstance(pending, _PendingRequest):
                continue
            age = now - pending.started
            lines.append(
                f"  id {request_id}: {pending.label} age={age:.3f}s "
                f"params={compact_json(pending.params, 500)}"
            )
        return "\n".join(lines) if lines else "  <none>"

    def _completed_requests_summary(self):
        completed = "\n".join(
            f"  id {entry['id']}: {entry['label']} in {entry['elapsed']:.3f}s"
            for entry in self.completed_requests
        )
        return completed or "  <none>"

    def _server_requests_summary(self):
        now = time.monotonic()
        lines = []
        for entry in self.server_requests:
            age = now - entry["received"]
            lines.append(
                f"  id {entry['id']}: {entry['method']} age={age:.3f}s "
                f"params={compact_json(entry.get('params'), 300)}"
            )
        return "\n".join(lines) if lines else "  <none>"

    def _notifications_summary(self):
        rows = self.notifications[-12:]
        if not rows:
            return "  <none>"
        return "\n".join(f"  {notification_summary(notification)}" for notification in rows)

    def _event_timeline_summary(self):
        now = time.monotonic()
        if not self.event_log:
            return "  <none>"
        return "\n".join(
            f"  +{entry['at'] - self.started_at:.3f}s "
            f"({now - entry['at']:.3f}s ago): {entry['label']}"
            for entry in self.event_log
        )

    def _last_notification_summary(self):
        if self.last_notification_at is None:
            return "last notification: <none>"
        return f"last notification: {time.monotonic() - self.last_notification_at:.3f}s ago"

    def _diagnostic_context(self):
        stderr_tail = "\n".join(self.stderr_lines)
        return (
            f"MCP client context:\n{self._client_context()}\n"
            f"pending MCP requests:\n{self._pending_requests_summary()}\n"
            f"recent completed MCP requests:\n{self._completed_requests_summary()}\n"
            f"recent server requests received from lean-beam-mcp:\n"
            f"{self._server_requests_summary()}\n"
            f"recent notifications:\n{self._notifications_summary()}\n"
            f"MCP event timeline ({self._last_notification_summary()}):\n"
            f"{self._event_timeline_summary()}\n"
            f"lean-beam-mcp stderr tail:\n{stderr_tail or '  <empty>'}"
        )

    def _timeout_message(self, expected_id, pending):
        elapsed = time.monotonic() - pending.started
        return (
            f"timed out waiting for MCP response id {expected_id} ({pending.label}) "
            f"for client {self.label!r} after {elapsed:.3f}s\n"
            f"{self._diagnostic_context()}"
        )

    def _pending_request(self, request_id):
        pending = self._requests.get(request_id)
        if pending is None:
            raise RuntimeError(f"unknown MCP request id {request_id!r}")
        if isinstance(pending, _RequestState):
            raise RuntimeError(f"MCP request id {request_id!r} was {pending.value}")
        return pending

    def read_response(self, expected_id, timeout=None):
        expected_id = canonical_request_id(expected_id)
        deadline = time.monotonic() + (self.timeout if timeout is None else timeout)
        with self._stdout_reader() as manual:
            with self.state_changed:
                self._check_reader_errors()
                pending = self._pending_request(expected_id)
            while True:
                with self.state_changed:
                    self._check_reader_errors()
                    if self._requests[expected_id] is not pending:
                        raise RuntimeError(f"MCP request id {expected_id!r} is no longer outstanding")
                    if pending.response is not None:
                        return self._consume_response(expected_id, pending)
                    if self.stdout_eof:
                        raise RuntimeError(f"lean-beam-mcp closed stdout before response id {expected_id}")
                    if self._disposing:
                        raise RuntimeError(f"MCP client disposed before response id {expected_id}")
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise RuntimeError(self._timeout_message(expected_id, pending))
                    if not manual:
                        self.state_changed.wait(remaining)
                        continue
                try:
                    line = self.stdout_lines.read_line(deadline=deadline)
                except TimeoutError:
                    continue
                except Exception as error:
                    self._record_stdout_error(error)
                    continue
                if not line:
                    self.stdout_eof = True
                    continue
                self._track_stdout_line(line)

    def _consume_response(self, request_id, pending):
        self._requests[request_id] = _RequestState.CONSUMED
        elapsed = time.monotonic() - pending.started
        self.completed_requests.append({"id": request_id, "label": pending.label, "elapsed": elapsed})
        self._record_event_locked(f"response id {request_id}: {pending.label} elapsed={elapsed:.3f}s")
        return pending.response

    def send_request(self, method, params=OMITTED, *, request_id=None):
        return self._send_request(method, params, request_id)

    def _send_request(self, method, params, request_id, *, reuse=False):
        with self.state_changed:
            if request_id is None:
                self._next_id += 1
                while self._next_id in self._requests:
                    self._next_id += 1
                request_id = self._next_id
            canonical_request_id(request_id)
            previous = self._requests.get(request_id)
            if reuse:
                if previous is not _RequestState.CONSUMED:
                    raise RuntimeError(f"can only reuse a consumed MCP request id, got {request_id!r}")
            elif previous is not None:
                raise RuntimeError(f"MCP request id must be fresh, got {request_id!r}")
            self._requests[request_id] = _RequestState.NEVER_SENT
        data = encode_message(_method_message(method, params, request_id=request_id))
        pending = _PendingRequest(request_label(method, params), params, time.monotonic())
        self._send_bytes(data, request_id=request_id, pending=pending)
        return request_id

    def request(self, method, params=OMITTED, *, request_id=None):
        request_id = self.send_request(method, params, request_id=request_id)
        return self.read_response(request_id)

    def request_reusing_id(self, method, params=OMITTED, *, request_id):
        """Exercise deliberate wire ID reuse. The scenario must distinguish successive replies."""
        self._send_request(method, params, request_id, reuse=True)
        return self.read_response(request_id)

    def close_input(self, timeout=None):
        seconds = self.shutdown_timeout if timeout is None else timeout
        self._close_input(time.monotonic() + seconds)

    def _close_input(self, deadline):
        with self.state_changed:
            self._input_closing = True
            self.state_changed.notify_all()
            while not self._input_done and self._input_error is None and not self._disposing:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise RuntimeError("timed out closing MCP stdin")
                self.state_changed.wait(remaining)
            if self._input_error is not None:
                raise RuntimeError(self._input_error)
            if self._disposing:
                raise RuntimeError("MCP client is being disposed")
            if self._send is not None:
                raise RuntimeError("MCP stdin stopped with an unsettled write")

    def response_ready(self, request_id):
        with self.state_changed:
            self._check_reader_errors()
            return self._pending_request(canonical_request_id(request_id)).response is not None

    def notify(self, method, params=OMITTED):
        self._record_event(f"client notification: {method}")
        self.send_message(_method_message(method, params))
