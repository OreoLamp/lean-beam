# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Report unsupported test premises independently of behavioral failures."""

import os
import socket
import sys


def host_skip(name, reason):
    reason = " ".join(str(reason).split())
    message = f"{name}: {reason}"
    if (os.environ.get("BEAM_TEST_FORBID_HOST_SKIPS") == "1"
            or any(os.environ.get(key, "").lower() in {"1", "true"}
                   for key in ("CI", "GITHUB_ACTIONS"))):
        raise SystemExit(f"host skip forbidden: {message}")
    print(f"host skip {message}", file=sys.stderr, flush=True)


def require_loopback():
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
    except OSError as error:
        raise SystemExit(
            f"Beam broker tests require IPv4 loopback TCP: {error}. "
            "Run on a host that permits local TCP listeners."
        ) from None


if __name__ == "__main__":
    if sys.argv[1:] == ["loopback"]:
        require_loopback()
    else:
        name, reason = sys.argv[1:]
        host_skip(name, reason)
