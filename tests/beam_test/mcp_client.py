# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Own the MCP subprocess and its line-oriented request/reply transport.

Callers choose the command, working directory, and environment. If the launcher
hands over an environment cleanup callback, close releases it after process wait
and reader joins.
"""

import collections
import json
import subprocess
import threading
import time

from .pipe_lines import PipeLineReader


def compact_json(value, limit=700):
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


def request_id_key(request_id):
    if isinstance(request_id, str):
        return ("string", request_id)
    if isinstance(request_id, bool) or not isinstance(request_id, int):
        raise RuntimeError(f"MCP request id must be a string or integer, got {request_id!r}")
    return ("number", request_id)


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
        cleanup_environment=None,
    ):
        self.cwd = cwd
        self.timeout = timeout
        self.label = label
        self.server_trace = server_trace
        self._cleanup_environment = cleanup_environment
        self.state_changed = threading.Condition(threading.RLock())
        self.stdin_lock = threading.Lock()
        self.next_id = 0
        self.server_requests = collections.deque(maxlen=20)
        self.pending_requests = {}
        self.responses = {}
        self.stdout_error = None
        self.stdout_eof = False
        self.completed_requests = collections.deque(maxlen=20)
        self.notifications = []
        self.event_log = collections.deque(maxlen=80)
        self.started_at = time.monotonic()
        self.last_notification_at = None
        self.stderr_lines = collections.deque(maxlen=80)
        self.shutdown_timeout = shutdown_timeout
        self.proc = subprocess.Popen(
            command,
            cwd=cwd,
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            bufsize=1,
        )
        self.stdout_lines = PipeLineReader(self.proc.stdout)
        self.stdout_read_delay = stdout_read_delay
        self.stdout_thread = None
        if drain_stdout:
            self.start_stdout_reader()
        self.stderr_thread = threading.Thread(target=self._drain_stderr, daemon=True)
        self.stderr_thread.start()
        self._record_event(f"process started pid={self.proc.pid}")

    def start_stdout_reader(self):
        if self.stdout_thread is not None:
            raise RuntimeError("MCP stdout reader is already running")
        self.stdout_thread = threading.Thread(target=self._drain_stdout, daemon=True)
        self.stdout_thread.start()

    def _drain_stdout(self):
        try:
            while line := self.stdout_lines.read_line():
                if self.stdout_read_delay:
                    time.sleep(self.stdout_read_delay)
                try:
                    message = json.loads(line.decode("utf-8"))
                except json.JSONDecodeError as err:
                    raise RuntimeError(f"stdout line is not valid JSON: {err}: {line!r}") from err
                if message.get("jsonrpc") != "2.0":
                    raise RuntimeError(f"bad JSON-RPC message: {message}")
                if "method" in message and "id" in message:
                    self.handle_server_request(message)
                    continue
                with self.state_changed:
                    if "method" in message:
                        self.last_notification_at = time.monotonic()
                        self.notifications.append(message)
                        self._record_event_locked(
                            f"server notification: {notification_summary(message)}"
                        )
                    else:
                        response_id = message.get("id")
                        response_key = request_id_key(response_id)
                        if response_key not in self.pending_requests:
                            raise RuntimeError(f"received response for unknown request id {response_id}: {message}")
                        if response_key in self.responses:
                            raise RuntimeError(f"received duplicate response id {response_id}: {message}")
                        self.responses[response_key] = message
                        self.state_changed.notify_all()
            with self.state_changed:
                self.stdout_eof = True
                self.state_changed.notify_all()
        except Exception as err:
            with self.state_changed:
                self.stdout_error = str(err)
                self.state_changed.notify_all()

    def read_stdout_message(self, label, *, timeout=None):
        """Read while automatic draining is paused; later draining inherits the same buffer."""
        if self.stdout_thread is not None:
            raise RuntimeError("MCP stdout already has a background reader")
        seconds = self.timeout if timeout is None else timeout
        try:
            line = self.stdout_lines.read_line(deadline=time.monotonic() + seconds)
        except TimeoutError:
            raise RuntimeError(label + "\n" + self._diagnostic_context())
        if not line:
            raise RuntimeError("MCP closed stdout: " + label + "\n" + self._diagnostic_context())
        try:
            return json.loads(line.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise RuntimeError(f"invalid MCP stdout while {label}: {error}: {line!r}")

    def _drain_stderr(self):
        try:
            for line in self.proc.stderr:
                self.stderr_lines.append(line.rstrip("\n"))
        except Exception as err:
            self.stderr_lines.append(f"<stderr drain failed: {err}>")

    def _record_event(self, label):
        with self.state_changed:
            self._record_event_locked(label)

    def _record_event_locked(self, label):
        self.event_log.append({"at": time.monotonic(), "label": label})

    def close(self):
        if self.proc.poll() is None:
            try:
                self.close_input()
            except Exception:
                self.proc.kill()
        try:
            self.proc.wait(timeout=self.shutdown_timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=self.shutdown_timeout)
        if self.stdout_thread is not None:
            self.stdout_thread.join(timeout=1)
        self.stderr_thread.join(timeout=1)
        if self._cleanup_environment is not None:
            self._cleanup_environment()
        stderr = "\n".join(self.stderr_lines)
        if not self.server_trace and stderr.strip():
            raise RuntimeError(f"lean-beam-mcp wrote unexpected stderr:\n{stderr}")

    def send_message(self, message):
        if self.proc.poll() is not None:
            raise RuntimeError("lean-beam-mcp exited before request")
        line = json.dumps(message, separators=(",", ":"))
        with self.stdin_lock:
            self.proc.stdin.write(line + "\n")
            self.proc.stdin.flush()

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

    def _request_label(self, request_id):
        pending = self.pending_requests.get(request_id_key(request_id))
        if pending is None:
            return "<unknown request>"
        return pending["label"]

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
        lines = []
        for _request_key, pending in sorted(self.pending_requests.items()):
            request_id = pending["id"]
            age = now - pending["started"]
            lines.append(
                f"  id {request_id}: {pending['label']} age={age:.3f}s "
                f"params={compact_json(pending.get('params'), 500)}"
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

    def _timeout_message(self, expected_id):
        label = self._request_label(expected_id)
        pending = self.pending_requests.get(request_id_key(expected_id))
        elapsed = time.monotonic() - pending["started"] if pending is not None else 0.0
        return (
            f"timed out waiting for MCP response id {expected_id} ({label}) "
            f"for client {self.label!r} after {elapsed:.3f}s\n"
            f"{self._diagnostic_context()}"
        )

    def read_response(self, expected_id, timeout=None):
        if self.stdout_thread is None:
            raise RuntimeError("MCP stdout reader is disabled")
        response_key = request_id_key(expected_id)
        deadline = time.monotonic() + (self.timeout if timeout is None else timeout)
        with self.state_changed:
            while response_key not in self.responses:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise RuntimeError(self._timeout_message(expected_id))
                if self.stdout_error is not None:
                    raise RuntimeError(f"failed reading lean-beam-mcp stdout: {self.stdout_error}")
                if self.stdout_eof:
                    raise RuntimeError(f"lean-beam-mcp closed stdout before response id {expected_id}")
                if self.proc.poll() is not None:
                    stderr = "\n".join(self.stderr_lines)
                    raise RuntimeError(f"lean-beam-mcp exited early with code {self.proc.returncode}\n{stderr}")
                self.state_changed.wait(timeout=min(remaining, 0.1))
            response = self.responses.pop(response_key)
            pending = self.pending_requests.pop(response_key, None)
            if pending is not None:
                elapsed = time.monotonic() - pending["started"]
                self.completed_requests.append(
                    {
                        "id": expected_id,
                        "label": pending["label"],
                        "elapsed": elapsed,
                    }
                )
                self._record_event_locked(
                    f"response id {expected_id}: {pending['label']} elapsed={elapsed:.3f}s"
                )
            return response

    def send_request(self, method, params=None, *, request_id=None):
        with self.state_changed:
            if request_id is None:
                self.next_id += 1
                request_id = self.next_id
            request_key = request_id_key(request_id)
            if request_key in self.pending_requests or request_key in self.responses:
                raise RuntimeError(f"duplicate pending MCP request id {request_id!r}")
            label = request_label(method, params)
            self.pending_requests[request_key] = {
                "id": request_id,
                "label": label,
                "method": method,
                "params": params,
                "started": time.monotonic(),
            }
            self._record_event_locked(f"request id {request_id}: {label}")
        message = {"jsonrpc": "2.0", "id": request_id, "method": method}
        if params is not None:
            message["params"] = params
        self.send_message(message)
        return request_id

    def request(self, method, params=None, *, request_id=None):
        request_id = self.send_request(method, params, request_id=request_id)
        return self.read_response(request_id)

    def close_input(self):
        if self.proc.stdin and not self.proc.stdin.closed:
            self.proc.stdin.close()

    def wait_for_exit_after_eof(self, timeout):
        try:
            return self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            raise RuntimeError(
                f"timed out waiting {timeout:.1f}s for lean-beam-mcp to exit after EOF\n"
                f"{self._diagnostic_context()}"
            )

    def response_ready(self, request_id):
        with self.state_changed:
            return request_id_key(request_id) in self.responses

    def forget_request(self, request_id):
        request_key = request_id_key(request_id)
        with self.state_changed:
            if request_key in self.responses:
                raise RuntimeError(f"request id {request_id!r} unexpectedly received a response")
            self.pending_requests.pop(request_key, None)

    def notify(self, method, params=None):
        message = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            message["params"] = params
        self._record_event(f"client notification: {method}")
        self.send_message(message)
