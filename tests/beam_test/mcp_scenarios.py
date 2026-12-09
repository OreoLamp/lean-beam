# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Launch test scenarios and provide opt-in request builders and assertions."""

import os
import platform
import re
import shutil
import tempfile
import time
from contextlib import ExitStack
from pathlib import Path

from .cleanup import cleanup_on_exit
from .json_wire import same_json_scalar
from .mcp_client import McpClient
from .mcp_protocol import MCP_LEGACY_PROTOCOL_VERSION, MCP_MODERN_PROTOCOL_VERSION, MCP_TRACE_HEADER, OMITTED
from .mcp_text import ToolText, extract_tool_text, parse_tool_text
from .test_env import prepare_execution_environment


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
    return lines


def with_modern_metadata(params=OMITTED, *, log_level=None):
    params = {} if params is OMITTED else params
    if not isinstance(params, dict):
        raise TypeError("modern metadata builder requires an object for params")
    meta = params.get("_meta", {})
    if not isinstance(meta, dict):
        raise TypeError("modern metadata builder requires an object for _meta")
    generated = {
        "io.modelcontextprotocol/protocolVersion": MCP_MODERN_PROTOCOL_VERSION,
        "io.modelcontextprotocol/clientCapabilities": {},
        "io.modelcontextprotocol/clientInfo": {"name": "lean-beam-mcp-test", "version": "0"},
    }
    log_key = "io.modelcontextprotocol/logLevel"
    if conflicts := meta.keys() & (generated.keys() | {log_key}):
        raise ValueError(f"modern metadata builder owns these keys: {sorted(conflicts)}")
    if log_level is not None:
        generated[log_key] = log_level
    return {**params, "_meta": {**meta, **generated}}


# Roots of launched clients whose environment cleanup has not run; the pytest leak check reads it.
LIVE_ENVIRONMENT_ROOTS: set[Path] = set()


def launch_mcp_client(
    command,
    *,
    cwd,
    timeout,
    server_trace=False,
    diagnostics_watchdog_ms="10000",
    extra_env=None,
    context_lines=(),
    **transport_options,
) -> McpClient:
    """Launch the MCP transport with a fixture-owned child environment."""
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
    LIVE_ENVIRONMENT_ROOTS.add(environment_root)

    cleanup = ExitStack()
    cleanup.callback(LIVE_ENVIRONMENT_ROOTS.discard, environment_root)
    cleanup.callback(shutil.rmtree, environment_root)
    with cleanup_on_exit(cleanup.close):
        env = prepare_execution_environment(environment_root, overrides=overrides)
        settings = (
            f"diagnostics watchdog (ms): {env.get('LEAN_BEAM_BROKER_WAIT_DIAGNOSTICS_WATCHDOG_MS', '<unset>')}",
            f"status delay (ms): {env.get('LEAN_BEAM_MCP_TEST_STATUS_DELAY_MS', '<unset>')}",
        )
        return McpClient(
            command,
            cwd=cwd,
            env=env,
            timeout=timeout,
            server_trace=server_trace,
            context_lines=(*settings, *context_lines),
            take_environment_cleanup=lambda: cleanup.pop_all().close,
            **transport_options,
        )


# Trace IDs are rendered without type tags and writer IDs are truncated at 128 characters.
# These receipts are for scenarios that use distinct, short string IDs without spaces.
_TRACE_ID = re.compile(r"[A-Za-z][A-Za-z0-9_-]{0,126}")
_TRACE_CLOSE = "runtime close finished"
# Frame labels: StdioServer's `kind=... id=... method=...`, or StdioOutput's streamed workspace output.
_TRACE_FRAME = (
    r" (?:kind=(?:response id=(?P<id>.{0,128}) method=<none>"
    r"|error id=.{0,128} method=<none>|method id=.{0,128} method=.{0,128})"
    r"|workspace output)"
)
_TRACE_PHASES = {
    _TRACE_CLOSE: re.compile(""),
    "request execution started": re.compile(r" id=(?P<id>.*)"),
    "terminal response ready": re.compile(r" id=(?P<id>.*)"),
    "stdout write start": re.compile(_TRACE_FRAME + r" chars=[0-9]+"),
    "stdout write putStr done": re.compile(_TRACE_FRAME),
}


def trace_phase(line):
    header = MCP_TRACE_HEADER.match(line)
    if header is None:
        return None
    body = line[header.end() :]
    claimed = body.lstrip()
    for phase, pattern in _TRACE_PHASES.items():
        if not claimed.startswith(phase):
            continue
        match = pattern.fullmatch(claimed[len(phase) :])
        if match is None or body != " " + claimed:
            raise ValueError(f"malformed MCP trace for {phase!r}: {line}")
        if phase == _TRACE_CLOSE:
            return phase, None
        request_id = match["id"]
        if request_id is not None and _TRACE_ID.fullmatch(request_id):
            return phase, request_id
        return None
    return None


def wait_for_trace(client, phase, label, *, request_id=None, seconds=None):
    require(client.server_trace, "trace wait requires tracing to be enabled")
    if phase not in _TRACE_PHASES:
        raise ValueError(f"unknown MCP trace phase {phase!r}")
    if phase == _TRACE_CLOSE:
        if request_id is not None:
            raise ValueError(f"MCP trace phase {phase!r} has no request ID")
    elif type(request_id) is not str or not _TRACE_ID.fullmatch(request_id):
        raise ValueError(f"MCP trace phase {phase!r} requires a short string request ID, got {request_id!r}")
    deadline = time.monotonic() + (client.timeout if seconds is None else seconds)
    client.wait_for(lambda: client.has_stderr_receipt((phase, request_id)), deadline=deadline, label=label)


def progress_notifications(client, token):
    rows = []
    for notification in notifications_by_method(client.notifications, "notifications/progress"):
        params = progress_notification_params(notification, "progress notification")
        if same_json_scalar(params["progressToken"], token):
            rows.append(notification)
    return rows


def modern_request(client, method, params=OMITTED, *, request_id=None, log_level=None):
    return client.request(method, with_modern_metadata(params, log_level=log_level), request_id=request_id)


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


def call_tool(client, name, arguments=OMITTED) -> ToolText:
    params = {"name": name}
    if arguments is not OMITTED:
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
        isinstance(error, dict)
        and "result" not in response
        and type(error.get("code")) is int
        and isinstance(error.get("message"), str),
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
    require(notification.get("method") == method, f"{label}: unexpected notification method: {notification}")
    params = notification.get("params")
    require(isinstance(params, dict), f"{label}: notification missing params: {notification}")
    return params


def progress_notification_params(notification, label):
    params = notification_params(notification, "notifications/progress", label)
    require(type(params.get("progressToken")) in (str, int, float), f"{label}: invalid progress token: {notification}")
    require(type(params.get("progress")) in (int, float), f"{label}: progress is not numeric: {notification}")
    return params


def require_progress_sequence(notifications, token, label):
    # Fast work may finish before the writer sends optional progress. Gated callers of
    # wait_for_progress_notification test liveness while execution is still outstanding.
    progress_values = []
    for notification in notifications:
        params = progress_notification_params(notification, label)
        require(same_json_scalar(params["progressToken"], token), f"{label}: wrong progress token: {notification}")
        progress = params["progress"]
        if progress_values:
            require(progress > progress_values[-1], f"{label}: progress is not strictly increasing: {notifications}")
        progress_values.append(progress)
        message = params.get("message")
        require(
            message is None or isinstance(message, str), f"{label}: progress message is not a string: {notification}"
        )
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
    def first_status():
        return next(iter(status_log_notifications(client, request_id)), None)

    return client.wait_for(
        first_status, deadline=time.monotonic() + timeout, label=f"{label} (beam.status requestId={request_id!r})"
    )


def tool_payload(result, label="tool result", *, expected_error=False) -> ToolText:
    return parse_tool_text(extract_tool_text(result, label, expected_error=expected_error))


def workspace_descriptor(root):
    return {"root": str(Path(root).resolve())}


def workspace_arguments(root, arguments=OMITTED):
    arguments = {} if arguments is OMITTED else arguments
    if not isinstance(arguments, dict):
        raise TypeError("workspace builder requires an object for arguments")
    if "workspace" in arguments:
        raise ValueError("workspace builder requires arguments without workspace")
    return {**arguments, "workspace": workspace_descriptor(root)}
