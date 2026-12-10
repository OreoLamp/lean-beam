# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Own the MCP subprocess and its line-oriented request/reply transport.

Callers choose the command, working directory, and environment. Successful
scenarios call finish to check the exchange.
The method encoder preserves supplied JSON values, including null.
Outstanding requests carry reply and diagnostic state. The ID history reserves
IDs before sending and preserves their disposition after settlement.
"""

import collections
import json
import subprocess
import threading
import time
from contextlib import contextmanager
from dataclasses import dataclass
from enum import Enum
from itertools import islice

from .cleanup import run_cleanup
from .json_wire import encode_frame
from .mcp_protocol import MCP_TRACE_HEADER, OMITTED, canonical_request_id, decode_mcp_frame, decode_tracked_message
from .pipe_lines import PipeLineReader
from .processes import Owned

# Production terminal frames cap at 8 MiB. The stderr smoke writes a 256 KiB line.
_STDOUT_FRAME_BYTES = 16 * 1024 * 1024
_STDERR_LINE_BYTES = 512 * 1024
# Pressure cases produce up to 150 source diagnostics plus progress and status.
_NOTIFICATION_COUNT = 2048
_NOTIFICATION_BYTES = 16 * 1024 * 1024
_STDERR_RECEIPT_COUNT = 512
_DIAGNOSTIC_PENDING_COUNT = 80
_DIAGNOSTIC_TEXT = 2048


def _abbreviate(text, limit):
    if len(text) <= limit:
        return text
    return text[: limit - 3] + "..."


def compact_json(value, limit=700):
    if value is OMITTED:
        return "<omitted>"
    try:
        text = json.dumps(value, separators=(",", ":"), sort_keys=True)
    except TypeError:
        text = repr(value)
    return _abbreviate(text, limit)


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
    preview: str
    started: float
    response: dict | None = None


@dataclass(slots=True)
class _Send:
    data: bytes


@dataclass(frozen=True, slots=True)
class _DiagnosticRows:
    rows: tuple
    total: int

    def heading(self, title):
        return f"{title} ({self.total} total, {self.total - len(self.rows)} omitted):"


class _DiagnosticTail:
    """Keep the newest records and count every append, including records that were evicted."""

    def __init__(self, limit):
        self.rows = collections.deque(maxlen=limit)
        self.total = 0

    def append(self, row):
        self.rows.append(row)
        self.total += 1

    def snapshot(self):
        return _DiagnosticRows(tuple(self.rows), self.total)


@dataclass(frozen=True, slots=True)
class _DiagnosticSnapshot:
    now: float
    pending: _DiagnosticRows
    completed: _DiagnosticRows
    events: _DiagnosticRows
    stderr: _DiagnosticRows
    last_notification_at: float | None


class McpClient:
    """Settle the leader and inherited pipes before releasing the owned environment.

    Fixtures that spawn detached descendants with redirected pipes own their
    settlement. The Linux unit suite detects surviving descendants through its
    subreaper.
    """

    def __init__(
        self,
        command,
        *,
        cwd,
        env,
        timeout,
        label="mcp-client",
        server_trace=False,
        trace_only_stderr=False,
        drain_stdout=True,
        shutdown_timeout=5,
        take_environment_cleanup=None,
        context_lines=(),
        stderr_receipt=None,
    ):
        self.cwd = cwd
        self.timeout = timeout
        self.label = label
        self.server_trace = server_trace
        self._trace_only_stderr = trace_only_stderr
        self._first_non_trace_stderr = None
        self._context_lines = tuple(_abbreviate(line, _DIAGNOSTIC_TEXT) for line in context_lines)
        self._stderr_receipt = stderr_receipt
        self._stderr_receipts = set()
        self._observation_revision = 0
        self._cleanup_environment = None
        self._state_changed = threading.Condition(threading.RLock())
        self._send = None
        self._input_closing = False
        self._input_done = False
        self._input_error = None
        self._disposing = False
        self._close_lock = threading.Lock()
        self._close_outcome = None
        self._next_id = 0
        self._outstanding: dict[str | int, _PendingRequest] = {}
        self._request_history: dict[str | int, _RequestState] = {}
        self._manual_stdout_active = False
        self.stdout_error = None
        self.stdout_eof = False
        self.stderr_error = None
        self.stderr_eof = False
        self._completed_requests = _DiagnosticTail(20)
        self._notifications = []
        self._notification_bytes = 0
        self._event_log = _DiagnosticTail(80)
        self.started_at = time.monotonic()
        self.last_notification_at = None
        self._stderr_lines = _DiagnosticTail(80)
        self.shutdown_timeout = shutdown_timeout
        self.stdin_thread = None
        self.stdout_thread = None
        self.stderr_thread = None
        self.proc = Owned(
            command, cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0
        )
        try:
            if take_environment_cleanup is not None:
                self._cleanup_environment = take_environment_cleanup()
            self.stdout_lines = PipeLineReader(self.proc.stdout, max_bytes=_STDOUT_FRAME_BYTES)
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
        with self._state_changed:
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
                    self._track_stdout_line(line)
            self._record_stdout_eof()
        except Exception as error:
            self._record_stdout_error(error)

    def _record_stdout_error(self, error):
        message = _abbreviate(str(error), _DIAGNOSTIC_TEXT)
        with self._state_changed:
            if self.stdout_error is None:
                self.stdout_error = message
            self._state_changed.notify_all()

    def _record_stdout_eof(self):
        with self._state_changed:
            self.stdout_eof = True
            self._state_changed.notify_all()

    def _track_stdout_line(self, line):
        try:
            self._observe_stdout_line(line)
        except Exception as error:
            self._record_stdout_error(error)

    def _observe_stdout_line(self, line):
        message = decode_tracked_message(line)
        if "method" in message:
            if "id" in message:
                raise RuntimeError(f"lean-beam-mcp emitted forbidden server request {message['method']!r}: {message}")
            summary = notification_summary(message)
            with self._state_changed:
                if (
                    len(self._notifications) >= _NOTIFICATION_COUNT
                    or self._notification_bytes + len(line) > _NOTIFICATION_BYTES
                ):
                    raise RuntimeError("MCP notification retention limit exceeded")
                self.last_notification_at = time.monotonic()
                self._notifications.append(message)
                self._notification_bytes += len(line)
                self._record_event_locked(f"server notification: {summary}")
                self._signal_observation_locked()
            return
        response_id = message["id"]
        with self._state_changed:
            pending = self._outstanding.get(response_id)
            if pending is None:
                previous = self._request_history.get(response_id)
                if previous is _RequestState.CONSUMED:
                    raise RuntimeError(f"received duplicate response id {response_id!r}: {message}")
                state = "unknown" if previous is None else previous.value
                raise RuntimeError(f"received response for {state} request id {response_id!r}: {message}")
            if pending.response is not None:
                raise RuntimeError(f"received duplicate response id {response_id!r}: {message}")
            pending.response = message
            self._signal_observation_locked()

    @contextmanager
    def _stdout_reader(self, *, raw=False):
        with self._state_changed:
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
                with self._state_changed:
                    self._manual_stdout_active = False
                    self._state_changed.notify_all()

    def read_raw_message(self, label, *, timeout=None):
        """Read one raw JSON frame without interpreting it as tracked traffic."""
        seconds = self.timeout if timeout is None else timeout
        with self._stdout_reader(raw=True):
            with self._state_changed:
                self._check_reader_errors()
            try:
                try:
                    line = self.stdout_lines.read_line(deadline=time.monotonic() + seconds)
                finally:
                    with self._state_changed:
                        self._check_reader_errors()
            except TimeoutError:
                raise RuntimeError(label + "\n" + self.diagnostic_context()) from None
        if not line:
            self._record_stdout_eof()
            raise RuntimeError("MCP closed stdout: " + label + "\n" + self.diagnostic_context())
        return decode_mcp_frame(line)

    def _drain_stderr(self):
        try:
            with self.proc.stderr as stderr:
                reader = PipeLineReader(stderr, max_bytes=_STDERR_LINE_BYTES)
                while line := reader.read_line():
                    try:
                        self._observe_stderr_line(line)
                    except Exception as error:
                        self._record_stderr_error(error)
            with self._state_changed:
                self.stderr_eof = True
                self._signal_observation_locked()
        except Exception as error:
            self._record_stderr_error(error)

    def _observe_stderr_line(self, line):
        text = line.decode("utf-8").removesuffix("\n").removesuffix("\r")
        summary = _abbreviate(text, _DIAGNOSTIC_TEXT)
        with self._state_changed:
            self._stderr_lines.append(summary)
            if self._trace_only_stderr and self._first_non_trace_stderr is None:
                header = MCP_TRACE_HEADER.match(text)
                if header is None or not text.startswith(" ", header.end()):
                    self._first_non_trace_stderr = summary
        if self._stderr_receipt is None:
            return
        receipt = self._stderr_receipt(text)
        if receipt is None:
            return
        with self._state_changed:
            if receipt in self._stderr_receipts:
                return
            if len(self._stderr_receipts) >= _STDERR_RECEIPT_COUNT:
                raise RuntimeError("MCP stderr phase receipt limit exceeded")
            self._stderr_receipts.add(receipt)
            self._signal_observation_locked()

    def _record_stderr_error(self, error):
        message = _abbreviate(str(error), _DIAGNOSTIC_TEXT)
        with self._state_changed:
            if self.stderr_error is None:
                self.stderr_error = message
            self._state_changed.notify_all()

    def _check_reader_errors(self):
        if self.stdout_error is not None:
            raise RuntimeError(f"failed reading lean-beam-mcp stdout: {self.stdout_error}")
        if self.stderr_error is not None:
            raise RuntimeError(f"failed reading lean-beam-mcp stderr: {self.stderr_error}")

    def _write_stdin(self):
        try:
            with self.proc.stdin as stdin:
                while True:
                    with self._state_changed:
                        self._state_changed.wait_for(lambda: self._send is not None or self._input_closing)
                        send = self._send
                        if send is None:
                            return
                    remaining = memoryview(send.data)
                    while remaining:
                        count = stdin.write(remaining)
                        if not count:
                            raise OSError("MCP stdin write made no progress")
                        remaining = remaining[count:]
                    with self._state_changed:
                        self._send = None
                        self._state_changed.notify_all()
        except Exception as error:
            with self._state_changed:
                if self._input_error is None:
                    self._input_error = f"writing MCP stdin failed; delivery is unconfirmed: {error}"
        finally:
            with self._state_changed:
                self._input_done = True
                self._state_changed.notify_all()

    def _record_event(self, label):
        with self._state_changed:
            self._record_event_locked(label)

    def _record_event_locked(self, label):
        self._event_log.append((time.monotonic(), _abbreviate(label, _DIAGNOSTIC_TEXT)))

    def _signal_observation_locked(self):
        self._observation_revision += 1
        self._state_changed.notify_all()

    @property
    def notifications(self):
        """Snapshot retained notifications. Treat decoded messages as read-only."""
        with self._state_changed:
            return self._notifications.copy()

    def clear_notifications(self):
        with self._state_changed:
            self._notifications.clear()
            self._notification_bytes = 0
            self._signal_observation_locked()

    @property
    def stderr_lines(self):
        with self._state_changed:
            return tuple(self._stderr_lines.rows)

    def has_stderr_receipt(self, receipt):
        if self._stderr_receipt is None:
            raise RuntimeError("MCP client is missing a stderr receipt parser")
        with self._state_changed:
            return receipt in self._stderr_receipts

    def _active_pipes(self, deadline):
        active = []
        for name, thread in (
            ("stdin", self.stdin_thread),
            ("stdout", self.stdout_thread),
            ("stderr", self.stderr_thread),
        ):
            if thread is not None and thread.ident is not None:
                thread.join(timeout=max(0, deadline - time.monotonic()))
                if thread.is_alive():
                    active.append(name)
        with self._state_changed:
            while self._manual_stdout_active:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    active.append("stdout")
                    break
                self._state_changed.wait(remaining)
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
                f"timed out waiting {seconds:.1f}s for lean-beam-mcp to exit after EOF\n{self.diagnostic_context()}"
            ) from None
        active = self._active_pipes(deadline)
        self._check_reader_errors()
        if active:
            raise RuntimeError(f"MCP pipe workers did not settle after exit: {', '.join(active)}")
        if not stdout_closed and not self.stdout_eof:
            raise RuntimeError("MCP stdout reader stopped without observing EOF")
        if not self.stderr_eof:
            raise RuntimeError("MCP stderr reader stopped without observing EOF")

        if status != expected_exit:
            raise RuntimeError(
                f"lean-beam-mcp exited with code {status}, expected {expected_exit}\n{self.diagnostic_context()}"
            )
        with self._state_changed:
            unresolved = {
                request_id for request_id, state in self._request_history.items() if state is _RequestState.UNANSWERED
            }
            unread = []
            for request_id, request in self._outstanding.items():
                if request.response is None:
                    unresolved.add(request_id)
                else:
                    unread.append(request_id)
            if unread:
                raise RuntimeError(f"unread MCP responses at finish: {unread}")
            expected = {canonical_request_id(request_id) for request_id in unanswered}
            if unresolved != expected:
                raise RuntimeError(
                    f"MCP requests still pending at finish: {unresolved}. "
                    f"Expected only these unanswered requests: {expected}"
                )
        if not self.server_trace and self._stderr_lines.total:
            raise RuntimeError("lean-beam-mcp wrote unexpected stderr:\n" + "\n".join(self.stderr_lines))
        if self._first_non_trace_stderr is not None:
            raise RuntimeError(
                f"lean-beam-mcp wrote unexpected non-trace stderr for {self.label!r}: {self._first_non_trace_stderr!r}"
            )
        with self._state_changed:
            for request_id in expected:
                self._outstanding.pop(request_id, None)
                self._request_history[request_id] = _RequestState.UNANSWERED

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
        with self._state_changed:
            self._disposing = True
            self._input_closing = True
            force = self._send is not None or self.stdin_thread is None or self.stdin_thread.ident is None
            self._state_changed.notify_all()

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
        self.send_raw(encode_frame(message))

    def send_raw(self, data):
        """Write literal bytes with the same deadline and disposal rules as tracked sends."""
        self._send_bytes(data)

    def _send_bytes(self, data, *, request_id=None, pending=None):
        if self.proc.poll() is not None:
            raise RuntimeError("lean-beam-mcp exited before request")
        deadline = time.monotonic() + self.timeout
        with self._state_changed:
            while self._send is not None and not self._input_closing and not self._input_done:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise RuntimeError("timed out waiting to write MCP stdin")
                self._state_changed.wait(remaining)
            if self._input_error is not None:
                raise RuntimeError(self._input_error)
            if self._input_closing or self._input_done:
                raise RuntimeError("MCP stdin is closing")
            send = _Send(data)
            if pending is not None:
                del self._request_history[request_id]
                self._outstanding[request_id] = pending
                self._record_event_locked(f"request id {request_id}: {pending.label}")
            self._send = send
            self._state_changed.notify_all()
            while self._send is send and not self._disposing and not self._input_done:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    self._input_error = "timed out writing MCP stdin; delivery is unconfirmed"
                    self._input_closing = True
                    self._state_changed.notify_all()
                    break
                self._state_changed.wait(remaining)
            if self._send is not send:
                return
            if self._input_error is not None:
                raise RuntimeError(self._input_error)
            raise RuntimeError("MCP stdin write interrupted; delivery is unconfirmed")

    def _diagnostic_snapshot(self):
        with self._state_changed:
            pending = tuple(
                (request_id, request.label, request.started, request.preview)
                for request_id, request in islice(self._outstanding.items(), _DIAGNOSTIC_PENDING_COUNT)
            )
            return _DiagnosticSnapshot(
                time.monotonic(),
                _DiagnosticRows(pending, len(self._outstanding)),
                self._completed_requests.snapshot(),
                self._event_log.snapshot(),
                self._stderr_lines.snapshot(),
                self.last_notification_at,
            )

    def diagnostic_context(self):
        snapshot = self._diagnostic_snapshot()
        lines = [
            "MCP client context:",
            f"client label: {self.label}",
            f"working directory: {self.cwd}",
            f"process pid: {self.proc.pid}",
            f"request timeout: {self.timeout}s",
            f"server_trace: {self.server_trace}",
            *self._context_lines,
            snapshot.pending.heading("pending MCP requests"),
        ]
        lines.extend(
            f"  id {compact_json(request_id, 128)}: {label} age={snapshot.now - started:.3f}s frame={preview}"
            for request_id, label, started, preview in snapshot.pending.rows
        )
        if not snapshot.pending.rows:
            lines.append("  <none>")
        lines.append(snapshot.completed.heading("recent completed MCP requests"))
        lines.extend(
            f"  id {compact_json(request_id, 128)}: {label} in {elapsed:.3f}s"
            for request_id, label, elapsed in snapshot.completed.rows
        )
        if not snapshot.completed.rows:
            lines.append("  <none>")
        last = snapshot.last_notification_at
        last_notification = "<none>" if last is None else f"{snapshot.now - last:.3f}s ago"
        lines.append(snapshot.events.heading(f"MCP event timeline (last notification: {last_notification})"))
        lines.extend(
            f"  +{at - self.started_at:.3f}s ({snapshot.now - at:.3f}s ago): {label}"
            for at, label in snapshot.events.rows
        )
        lines.append(snapshot.stderr.heading("lean-beam-mcp stderr tail"))
        lines.extend(snapshot.stderr.rows or ("  <empty>",))
        return "\n".join(lines)

    def wait_for(self, predicate, *, deadline, label):
        """Wait for a truthy observation from a nonblocking, read-only predicate.

        Predicates may inspect notifications, phase receipts, or buffered replies.
        A revision check covers observations made while the predicate runs outside the lock.
        """
        while True:
            with self._state_changed:
                self._check_reader_errors()
                revision = self._observation_revision
            value = predicate()
            with self._state_changed:
                self._check_reader_errors()
                if self._disposing:
                    raise RuntimeError(f"MCP client disposed while waiting for {label}")
                if value:
                    return value
                remaining = deadline - time.monotonic()
                if revision != self._observation_revision and remaining > 0:
                    continue
                if self.stdout_eof:
                    raise RuntimeError(f"lean-beam-mcp closed stdout while waiting for {label}")
                if remaining <= 0:
                    break
                self._state_changed.wait(remaining)
        raise RuntimeError(f"timed out waiting for {label}\n{self.diagnostic_context()}")

    def _timeout_message(self, expected_id, pending):
        elapsed = time.monotonic() - pending.started
        return (
            f"timed out waiting for MCP response id {expected_id} ({pending.label}) "
            f"for client {self.label!r} after {elapsed:.3f}s\n"
            f"{self.diagnostic_context()}"
        )

    def _pending_request(self, request_id):
        if pending := self._outstanding.get(request_id):
            return pending
        if previous := self._request_history.get(request_id):
            raise RuntimeError(f"MCP request id {request_id!r} was {previous.value}")
        raise RuntimeError(f"unknown MCP request id {request_id!r}")

    def read_response(self, expected_id, timeout=None):
        """Manual reads check stream health before and after each bounded stdout read."""
        expected_id = canonical_request_id(expected_id)
        deadline = time.monotonic() + (self.timeout if timeout is None else timeout)
        with self._stdout_reader() as manual:
            with self._state_changed:
                self._check_reader_errors()
                pending = self._pending_request(expected_id)
            while True:
                with self._state_changed:
                    self._check_reader_errors()
                    if self._outstanding.get(expected_id) is not pending:
                        raise RuntimeError(f"MCP request id {expected_id!r} is no longer outstanding")
                    if pending.response is not None:
                        return self._consume_response(expected_id, pending)
                    if self.stdout_eof:
                        raise RuntimeError(f"lean-beam-mcp closed stdout before response id {expected_id}")
                    if self._disposing:
                        raise RuntimeError(f"MCP client disposed before response id {expected_id}")
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        break
                    if not manual:
                        self._state_changed.wait(remaining)
                        continue
                try:
                    line = self.stdout_lines.read_line(deadline=deadline)
                except TimeoutError:
                    continue
                except Exception as error:
                    self._record_stdout_error(error)
                    continue
                if not line:
                    self._record_stdout_eof()
                    continue
                self._track_stdout_line(line)
        raise RuntimeError(self._timeout_message(expected_id, pending))

    def _consume_response(self, request_id, pending):
        del self._outstanding[request_id]
        self._request_history[request_id] = _RequestState.CONSUMED
        elapsed = time.monotonic() - pending.started
        self._completed_requests.append((request_id, pending.label, elapsed))
        self._record_event_locked(f"response id {request_id}: {pending.label} elapsed={elapsed:.3f}s")
        self._signal_observation_locked()
        return pending.response

    def send_request(self, method, params=OMITTED, *, request_id=None):
        return self._send_request(method, params, request_id)

    def _send_request(self, method, params, request_id, *, reuse=False):
        with self._state_changed:
            if request_id is None:
                self._next_id += 1
                while self._next_id in self._outstanding or self._next_id in self._request_history:
                    self._next_id += 1
                request_id = self._next_id
            canonical_request_id(request_id)
            previous = self._request_history.get(request_id)
            if reuse:
                if previous is not _RequestState.CONSUMED:
                    raise RuntimeError(f"can only reuse a consumed MCP request id, got {request_id!r}")
            elif previous is not None or request_id in self._outstanding:
                raise RuntimeError(f"MCP request id must be fresh, got {request_id!r}")
            self._request_history[request_id] = _RequestState.NEVER_SENT
        data = encode_frame(_method_message(method, params, request_id=request_id))
        label = _abbreviate(request_label(method, params), _DIAGNOSTIC_TEXT)
        preview = _abbreviate(data[:501].decode("ascii").removesuffix("\n"), 500)
        pending = _PendingRequest(label, preview, time.monotonic())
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
        with self._state_changed:
            self._input_closing = True
            self._state_changed.notify_all()
            while not self._input_done and self._input_error is None and not self._disposing:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise RuntimeError("timed out closing MCP stdin")
                self._state_changed.wait(remaining)
            if self._input_error is not None:
                raise RuntimeError(self._input_error)
            if self._disposing:
                raise RuntimeError("MCP client is being disposed")
            if self._send is not None:
                raise RuntimeError("MCP stdin stopped with an unsettled write")

    def response_ready(self, request_id):
        with self._state_changed:
            self._check_reader_errors()
            return self._pending_request(canonical_request_id(request_id)).response is not None

    def notify(self, method, params=OMITTED):
        self._record_event(f"client notification: {method}")
        self.send_message(_method_message(method, params))
