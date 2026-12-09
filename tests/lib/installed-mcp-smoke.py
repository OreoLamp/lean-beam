#!/usr/bin/env python3

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Exercise an installed MCP executable in both protocol families and print a JSON summary.

The checks live in `beam_test.installed_mcp_smoke`; this entry point runs under a system
`python3` for the installer and native toolchain suites.
"""

import argparse
import json
import sys
from pathlib import Path

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from beam_test.installed_mcp_smoke import protocol_families
from beam_test.test_env import prepare_legacy_python


def main():
    prepare_legacy_python()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server")
    parser.add_argument("project_root", type=Path)
    parser.add_argument("source", nargs="?", default="PositionEmptyLine.lean")
    parser.add_argument("--server-trace", action="store_true")
    parser.add_argument("--timeout", type=float, default=60, help="seconds per request")
    args = parser.parse_args()
    progress = protocol_families(
        [args.server], args.project_root, args.source, server_trace=args.server_trace, timeout=args.timeout
    )
    print(json.dumps({"ok": True, "progress": progress}, sort_keys=True))


if __name__ == "__main__":
    main()
