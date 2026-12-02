# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Launch MCP test scenarios and provide their request builders and assertions."""

from contextlib import ExitStack
import os
import platform
from pathlib import Path
import shutil
import tempfile
import time

from .cleanup import cleanup_on_exit
from .json_wire import same_json_scalar
from .mcp_client import McpClient
from .mcp_protocol import MCP_LEGACY_PROTOCOL_VERSION, MCP_MODERN_PROTOCOL_VERSION
from .mcp_text import extract_tool_text, parse_headers
from .test_env import prepare_execution_environment


CI_TIMEOUT_TRACKER = "https://github.com/leanprover/lean-beam/issues/110"
CI_TIMEOUT_TRACKER_NOTE = "\n".join(
    [
        f"Comment on {CI_TIMEOUT_TRACKER} if this scheduler-sensitive timeout hits an unrelated CI PR.",
        "Include:",
        "  - PR URL and branch",
        "  - failing GitHub Actions run URL and job URL",
        "  - job name, runner OS/arch, run attempt, and commit SHA",
        "  - failing test/scenario and this timeout headline",
        (
            "  - MCP stdio pending requests, completed requests, server requests, "
            "notifications, event timeline, stderr/server trace or watchdog lines, and fixture process details"
        ),
        "  - rerun URL and whether the rerun passed or reproduced",
    ]
)


def runtime_context_lines():
    lines = [
        f"platform: {platform.platform()}",
        f"machine: {platform.machine()}",
        f"python: {platform.python_implementation()} {platform.python_version()}",
        f"os.cpu_count: {os.cpu_count()}",
    ]
    if hasattr(os, "sched_getaffinity"):
        try:
            lines.append(f"sched_getaffinity: {len(os.sched_getaffinity(0))}")
        except OSError as err:
            lines.append(f"sched_getaffinity: <failed: {err}>")
    if hasattr(os, "getloadavg"):
        try:
            load1, load5, load15 = os.getloadavg()
            lines.append(f"loadavg: {load1:.2f} {load5:.2f} {load15:.2f}")
        except OSError as err:
            lines.append(f"loadavg: <failed: {err}>")
    for name in (
        "GITHUB_ACTIONS",
        "RUNNER_OS",
        "RUNNER_ARCH",
        "RUNNER_NAME",
        "ImageOS",
        "LEAN_NUM_THREADS",
        "LEAN_OPTIONS",
        "BEAM_MCP_STDIO_TIMEOUT",
        "BEAM_MCP_STDIO_SERVER_TRACE",
        "BEAM_MCP_STDIO_WAIT_DIAGNOSTICS_WATCHDOG_MS",
        "LEAN_BEAM_MCP_TEST_STATUS_DELAY_MS",
    ):
        lines.append(f"{name}: {os.environ.get(name, '<unset>')}")
    return lines


def with_modern_metadata(params=None, *, log_level=None):
    params = dict(params or {})
    meta = dict(params.get("_meta") or {})
    meta.update(
        {
            "io.modelcontextprotocol/protocolVersion": MCP_MODERN_PROTOCOL_VERSION,
            "io.modelcontextprotocol/clientCapabilities": {},
            "io.modelcontextprotocol/clientInfo": {
                "name": "lean-beam-mcp-test",
                "version": "0",
            },
        }
    )
    if log_level is not None:
        meta["io.modelcontextprotocol/logLevel"] = log_level
    params["_meta"] = meta
    return params


def _launch(
    create_client,
    command,
    *,
    cwd,
    timeout,
    server_trace=False,
    diagnostics_watchdog_ms="10000",
    extra_env=None,
    **transport_options,
):
    overrides = dict(extra_env or {})
    trace = {
        "LEAN_BEAM_MCP_TRACE": "1",
        "LEAN_BEAM_BROKER_TRACE": "1",
        "LEAN_BEAM_BROKER_WAIT_DIAGNOSTICS_WATCHDOG_MS": diagnostics_watchdog_ms,
    }
    if server_trace:
        overrides.update(trace)
    elif conflicting_keys := overrides.keys() & trace.keys():
        keys = ", ".join(sorted(conflicting_keys))
        raise ValueError(f"server_trace=False conflicts with extra_env keys: {keys}")

    environment_root = Path(tempfile.mkdtemp(prefix="beam-mcp-environment-")).resolve()

    cleanup = ExitStack()
    cleanup.callback(shutil.rmtree, environment_root)
    with cleanup_on_exit(cleanup.close):
        env = prepare_execution_environment(environment_root, overrides=overrides)
        return create_client(
            command, cwd=cwd, env=env, timeout=timeout, server_trace=server_trace,
            take_environment_cleanup=lambda: cleanup.pop_all().close,
            **transport_options,
        )


def launch_mcp_client(command, *, cwd, timeout, **options) -> McpClient:
    """Create a plain MCP transport with a fixture-owned child environment."""
    return _launch(McpClient, command, cwd=cwd, timeout=timeout, **options)


class LegacyStdioClient(McpClient):
    """Keep implicit workspace injection for the stdio runner's legacy fixtures."""

    def __init__(self, command, *, cwd, timeout, workspace_root, **options):
        self.workspace_root = workspace_root
        self.runtime_context = runtime_context_lines()
        _launch(super().__init__, command, cwd=cwd, timeout=timeout, **options)

    def _diagnostic_context(self):
        workspace = f"project root: {self.workspace_root}\n" if self.workspace_root is not None else ""
        runtime = "\n".join(f"  {line}" for line in self.runtime_context)
        return (
            f"{super()._diagnostic_context()}\n"
            f"{workspace}runtime context:\n{runtime}\n"
            f"CI timeout tracker:\n{CI_TIMEOUT_TRACKER_NOTE}"
        )

    def wait_for_trace(self, fragment, label, *, request_id=None, seconds=None):
        require(self.server_trace, "trace wait requires tracing to be enabled")
        deadline = time.monotonic() + (self.timeout if seconds is None else seconds)
        while True:
            if any(
                fragment in line and (request_id is None or request_id in line)
                for line in tuple(self.stderr_lines)
            ):
                return
            if time.monotonic() >= deadline or self.proc.poll() is not None:
                fail(label + "\n" + self._diagnostic_context())
            time.sleep(0.02)

    def send_request(self, method, params=None, *, request_id=None):
        if self.workspace_root is not None and method == "tools/call" and isinstance(params, dict):
            tool_name = params.get("name")
            if isinstance(tool_name, str) and tool_name.startswith("lean_"):
                params = dict(params)
                arguments = dict(params.get("arguments") or {})
                arguments.setdefault(
                    "workspace",
                    workspace_descriptor(self.workspace_root),
                )
                params["arguments"] = arguments
        return super().send_request(method, params, request_id=request_id)

    def request_without_workspace(self, method, params):
        request_id = super().send_request(method, params)
        return self.read_response(request_id)

    def progress_notifications(self, token):
        with self.state_changed:
            notifications = list(self.notifications)
        rows = []
        for notification in notifications_by_method(notifications, "notifications/progress"):
            params = progress_notification_params(notification, "progress notification")
            if same_json_scalar(params["progressToken"], token):
                rows.append(notification)
        return rows


def modern_request(client, method, params=None, *, request_id=None, log_level=None):
    return client.request(
        method,
        with_modern_metadata(params, log_level=log_level),
        request_id=request_id,
    )


def initialize(client):
    response = client.request(
        "initialize",
        {
            "protocolVersion": MCP_LEGACY_PROTOCOL_VERSION,
            "capabilities": {},
            "clientInfo": {"name": "lean-beam-mcp-test", "version": "0"},
        },
    )
    result = expect_result(response)
    require(
        result.get("protocolVersion") == MCP_LEGACY_PROTOCOL_VERSION,
        f"server negotiated unexpected protocol version: {result}",
    )
    tools = result.get("capabilities", {}).get("tools")
    require(isinstance(tools, dict), f"initialize did not advertise tools capability: {result}")
    logging = result.get("capabilities", {}).get("logging")
    require(isinstance(logging, dict), f"initialize did not advertise logging capability: {result}")
    client.notify("notifications/initialized")


def call_tool(client, name, arguments=None):
    params = {"name": name}
    if arguments is not None:
        params["arguments"] = arguments
    response = client.request("tools/call", params)
    result = expect_result(response)
    return tool_payload(result, f"tool {name}")


def expect_result(response):
    if "error" in response:
        fail(f"unexpected JSON-RPC error response: {response}")
    result = response.get("result")
    require(result is not None, f"missing JSON-RPC result: {response}")
    return result


def expect_error_code(response, code):
    error = response.get("error") if isinstance(response, dict) else None
    require(
        isinstance(error, dict) and "result" not in response
        and type(error.get("code")) is int and isinstance(error.get("message"), str),
        f"expected JSON-RPC error with integer code and string message, got {response}",
    )
    require(error.get("code") == code, f"expected JSON-RPC error code {code}, got {response}")
    return error


def expect_null_id_error(response, code):
    error = expect_error_code(response, code)
    require(response.get("jsonrpc") == "2.0", f"expected JSON-RPC 2.0 error, got {response}")
    require("id" in response and response["id"] is None, f"expected explicit null id, got {response}")
    return error


def require_modern_result_envelope(result, label):
    require(result.get("resultType") == "complete", f"{label} missing resultType: {result}")
    server_info = result.get("_meta", {}).get("io.modelcontextprotocol/serverInfo")
    require(
        isinstance(server_info, dict) and server_info.get("name") == "lean-beam-mcp",
        f"{label} missing serverInfo: {result}",
    )


def fail(message):
    raise RuntimeError(message)


def require(condition, message):
    if not condition:
        fail(message)


def notifications_by_method(notifications, method):
    return [notification for notification in notifications if notification.get("method") == method]


def notification_params(notification, method, label):
    require(
        notification.get("method") == method,
        f"{label}: unexpected notification method: {notification}",
    )
    params = notification.get("params")
    require(isinstance(params, dict), f"{label}: notification missing params: {notification}")
    return params


def progress_notification_params(notification, label):
    params = notification_params(notification, "notifications/progress", label)
    require(type(params.get("progressToken")) in (str, int, float),
            f"{label}: invalid progress token: {notification}")
    require(type(params.get("progress")) in (int, float),
            f"{label}: progress is not numeric: {notification}")
    return params


def require_progress_sequence(notifications, token, label):
    # Fast work may finish before the writer sends optional progress. Gated callers of
    # wait_for_progress_notification test liveness while execution is still outstanding.
    progress_values = []
    for notification in notifications:
        params = progress_notification_params(notification, label)
        require(same_json_scalar(params["progressToken"], token),
                f"{label}: wrong progress token: {notification}")
        progress = params["progress"]
        if progress_values:
            require(progress > progress_values[-1], f"{label}: progress is not strictly increasing: {notifications}")
        progress_values.append(progress)
        message = params.get("message")
        require(message is None or isinstance(message, str), f"{label}: progress message is not a string: {notification}")
    return progress_values


def status_log_notifications(client, request_id=None):
    rows = []
    for notification in notifications_by_method(client.notifications, "notifications/message"):
        params = notification_params(notification, "notifications/message", "status log notification")
        if params.get("logger") != "beam.status":
            continue
        data = params.get("data")
        if request_id is not None and (
            not isinstance(data, dict) or not same_json_scalar(data.get("requestId"), request_id)
        ):
            continue
        rows.append(notification)
    return rows


def wait_for_status_log(client, request_id, timeout, label):
    deadline = time.monotonic() + timeout
    with client.state_changed:
        while True:
            client._check_reader_errors()
            notifications = status_log_notifications(client, request_id)
            if notifications:
                return notifications[0]
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                fail(f"{label}: timed out waiting for beam.status requestId={request_id!r}")
            client.state_changed.wait(timeout=remaining)


def tool_payload(result, label="tool result", *, expected_error=False):
    text = extract_tool_text(result, label, expected_error=expected_error)
    payload = parse_headers(text)
    if "error" in payload and "code" not in payload:
        payload["code"] = payload["error"]
    payload["_raw"] = text
    return payload


def workspace_descriptor(root):
    return {"root": str(Path(root).resolve())}
