# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Launch MCP test scenarios and provide their request builders and assertions."""

import os
import platform
from pathlib import Path
import subprocess
import tempfile
import time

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
            "notifications, event timeline, stderr/server trace or watchdog lines, and process snapshot"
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


class McpScenarioClient(McpClient):
    """Legacy scenario conveniences layered over the shared transport.

    The stdio runner supplies a default workspace for its older fixtures. External
    scenarios send their workspace explicitly. Launch policy and diagnostic
    evidence live here so the transport can also be used with a literal environment.
    """

    def __init__(
        self,
        command,
        *,
        cwd,
        timeout,
        workspace_root=None,
        server_trace=False,
        diagnostics_watchdog_ms="10000",
        extra_env=None,
        **transport_options,
    ):
        self.workspace_root = workspace_root
        self.runtime_context = runtime_context_lines()
        overrides = dict(extra_env or {})
        trace = {
            "LEAN_BEAM_MCP_TRACE": "1",
            "LEAN_BEAM_BROKER_TRACE": "1",
            "LEAN_BEAM_BROKER_WAIT_DIAGNOSTICS_WATCHDOG_MS": diagnostics_watchdog_ms,
        }
        if server_trace:
            overrides.update(trace)
        else:
            for key in trace:
                overrides.pop(key, None)
        environment_root = tempfile.TemporaryDirectory(prefix="beam-mcp-environment-")
        try:
            env = prepare_execution_environment(Path(environment_root.name).resolve(), overrides=overrides)
            super().__init__(command, cwd=cwd, env=env, timeout=timeout, server_trace=server_trace,
                             cleanup_environment=environment_root.cleanup, **transport_options)
        except BaseException:
            environment_root.cleanup()
            raise

    def _diagnostic_context(self):
        workspace = f"project root: {self.workspace_root}\n" if self.workspace_root is not None else ""
        runtime = "\n".join(f"  {line}" for line in self.runtime_context)
        return (
            f"{super()._diagnostic_context()}\n"
            f"{workspace}runtime context:\n{runtime}\n"
            f"CI timeout tracker:\n{CI_TIMEOUT_TRACKER_NOTE}\n"
            f"process snapshot:\n{self._process_snapshot()}"
        )

    def _process_snapshot(self):
        try:
            out = subprocess.run(
                ["ps", "-ef"],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=5,
                check=False,
            )
        except Exception as err:
            return f"<ps failed: {err}>"
        needles = [
            "lean-beam-mcp",
            "beam-daemon",
            "beam-daemon-smo",
            "lean --server",
        ]
        lines = [
            line
            for line in out.stdout.splitlines()
            if any(needle in line for needle in needles)
        ]
        return "\n".join(lines[-40:]) if lines else "<no Beam/Lean processes found>"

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

    def modern_request(self, method, params=None, *, request_id=None, log_level=None):
        return self.request(
            method,
            with_modern_metadata(params, log_level=log_level),
            request_id=request_id,
        )

    def initialize(self):
        response = self.request(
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
        self.notify("notifications/initialized")

    def call_tool(self, name, arguments=None):
        params = {"name": name}
        if arguments is not None:
            params["arguments"] = arguments
        response = self.request("tools/call", params)
        result = expect_result(response)
        require(result.get("isError") is not True, f"tool {name} returned MCP tool error: {result}")
        return tool_payload(result, f"tool {name}")

    def progress_notifications(self, token):
        with self.state_changed:
            notifications = list(self.notifications)
        rows = []
        for notification in notifications_by_method(notifications, "notifications/progress"):
            params = notification_params(notification, "notifications/progress", "progress notification")
            if params.get("progressToken") == token:
                rows.append(notification)
        return rows


def expect_result(response):
    if "error" in response:
        fail(f"unexpected JSON-RPC error response: {response}")
    result = response.get("result")
    require(result is not None, f"missing JSON-RPC result: {response}")
    return result


def expect_error_code(response, code):
    error = response.get("error")
    require(isinstance(error, dict), f"expected JSON-RPC error response, got {response}")
    require(error.get("code") == code, f"expected JSON-RPC error code {code}, got {response}")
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


def status_log_notifications(client, request_id=None):
    rows = []
    for notification in notifications_by_method(client.notifications, "notifications/message"):
        params = notification_params(notification, "notifications/message", "status log notification")
        if params.get("logger") != "beam.status":
            continue
        data = params.get("data")
        if request_id is not None and (
            not isinstance(data, dict) or data.get("requestId") != request_id
        ):
            continue
        rows.append(notification)
    return rows


def wait_for_status_log(client, request_id, timeout, label):
    deadline = time.monotonic() + timeout
    with client.state_changed:
        while True:
            notifications = status_log_notifications(client, request_id)
            if notifications:
                return notifications[0]
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                fail(f"{label}: timed out waiting for beam.status requestId={request_id!r}")
            client.state_changed.wait(timeout=min(remaining, 0.05))


def tool_payload(result, label="tool result"):
    text = extract_tool_text(result, label)
    payload = parse_headers(text)
    if "error" in payload and "code" not in payload:
        payload["code"] = payload["error"]
    payload["_raw"] = text
    return payload


def workspace_descriptor(root):
    return {"root": str(Path(root).resolve())}
