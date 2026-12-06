# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The standalone broker's one-request connection and process settlement."""

import subprocess

from .broker_wire import BrokerConnection
from .cleanup import cleanup_on_exit
from .json_wire import same_json_scalar


def request(port, message, *, timeout):
    missing = object()
    request_id = message.get("clientRequestId", missing)
    with BrokerConnection.open(port, timeout=timeout) as connection:
        connection.write(message)
        while True:
            event = connection.read()
            if not isinstance(event, dict) or not isinstance(event.get("payload"), dict):
                raise ValueError("invalid broker stream event: expected an object with an object payload")  # noqa: TRY004
            if not same_json_scalar(event.get("clientRequestId", missing), request_id):
                raise ValueError(f"broker stream event has the wrong request ID: {event.get('clientRequestId')!r}")
            kind = event.get("kind")
            if kind == "response":
                connection.require_eof()
                return event["payload"]
            if kind not in ("fileProgress", "diagnostic", "workspaceOutput"):
                raise ValueError(f"unexpected broker stream event kind: {kind!r}")


def _shutdown(port):
    response = request(port, {"op": "shutdown"}, timeout=3)
    result = response.get("result")
    if (
        response.get("ok") is not True
        or "error" in response
        or not isinstance(result, dict)
        or result.get("shutdown") is not True
    ):
        raise ValueError(f"daemon rejected shutdown ({response})")


def _kill_and_reap(proc):
    with cleanup_on_exit(lambda: proc.wait(timeout=5)):
        proc.kill()


def stop_standalone_broker(proc, port, *, log):
    """Require acknowledged shutdown and a clean exit for a ready daemon."""
    status = proc.poll()
    if status is not None:
        raise RuntimeError(f"daemon exited before shutdown with status {status}. See {log}")

    problems = []
    if port is not None:
        try:
            _shutdown(port)
        except (OSError, EOFError, ValueError) as error:
            problems.append(f"shutdown request failed ({error})")
        try:
            status = proc.wait(timeout=5)
            if status != 0:
                problems.append(f"daemon exited with status {status}")
        except subprocess.TimeoutExpired:
            problems.append("daemon required a forced kill after the shutdown deadline")

    if port is None or status is None:
        # Without a validated readiness receipt there is no endpoint to shut down.
        # The process remains owned even if its port file was missing or malformed.
        try:
            _kill_and_reap(proc)
        except (OSError, subprocess.TimeoutExpired) as error:
            problems.append(f"could not confirm daemon exit ({error})")
            problems.extend(getattr(error, "__notes__", ()))
    if problems:
        raise RuntimeError(f"Standalone broker teardown failed: {', '.join(problems)}. See {log}")
