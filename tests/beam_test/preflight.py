# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check the prerequisites shared by focused runtime runners."""

import argparse
import json
import os
from pathlib import Path
import tempfile

if __package__:
    from .test_env import selected_elan_home
else:
    from test_env import selected_elan_home


def require_executable(path, recovery):
    if not path.is_file() or not os.access(path, os.X_OK):
        raise SystemExit(f"Missing executable {path}. {recovery}")


def require_installation(configured, selectors, executables, *, cwd=None):
    selectors = tuple(dict.fromkeys(selectors))
    recovery = ("Set BEAM_TEST_INSTALLATION to a complete installation built for "
                f"{', '.join(selectors)}. Run bash tests/test-beam-slow.sh to build one.")
    if not configured:
        raise SystemExit(recovery)
    installation = ((cwd or Path.cwd()) / configured).resolve()
    for executable in executables:
        require_executable(installation / executable, recovery)
    manifest = installation / "manifest.json"
    try:
        targets = json.loads(manifest.read_text(encoding="utf-8"))["components"]["targets"]
        for selector in selectors:
            matching = [target for target in targets if target["toolchain"] == selector]
            if len(matching) != 1:
                raise SystemExit(f"{manifest} must declare exactly one runtime for {selector}. {recovery}")
            target, = matching
            for component in ("lean", "daemon"):
                require_executable(installation / target[component], recovery)
            plugin = installation / target["plugin"]
            if not plugin.is_file():
                raise SystemExit(f"Missing plugin {plugin} for {selector}. {recovery}")
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise SystemExit(f"Cannot read test installation {manifest}: {error}. {recovery}") from None
    return installation


def require_pinned_sdk(toolchain_file):
    """Resolve the already-installed pinned SDK without invoking an Elan shim."""
    selector = toolchain_file.read_text(encoding="utf-8").strip()
    recovery = f"Run elan toolchain install {selector} before running this fixture."
    store = selected_elan_home()
    if store is not None:
        normalized = selector.replace("/", "--").replace(":", "---")
        for path in (store / "toolchains" / selector, store / "toolchains" / normalized):
            if path.is_dir():
                return path.resolve()
    raise SystemExit(f"Missing pinned SDK {selector} in the host Elan store. {recovery}")


def require_fixture_filesystem(root, *, symlinks=False):
    try:
        with tempfile.TemporaryDirectory(dir=root, prefix="filesystem-probe-") as directory:
            directory = Path(directory)
            sample = directory / "file"
            sample.write_bytes(b"Beam test fixture")
            if symlinks:
                (directory / "link").symlink_to(sample)
    except OSError as error:
        capability = "writable scratch with symlink support" if symlinks else "writable scratch"
        raise SystemExit(
            f"Test requires {capability} at {root}: {error}. "
            "Check available space, inodes and permissions, or select a suitable BEAM_TEST_TMP_ROOT."
        ) from None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    installation = commands.add_parser("installation")
    installation.add_argument("cwd", type=Path)
    installation.add_argument("--selector", required=True, action="append")
    installation.add_argument("executables", nargs="+")
    filesystem = commands.add_parser("filesystem")
    filesystem.add_argument("root", type=Path)
    filesystem.add_argument("--symlinks", action="store_true")
    args = parser.parse_args()
    if args.command == "installation":
        print(require_installation(os.environ.get("BEAM_TEST_INSTALLATION"), args.selector,
                                   args.executables, cwd=args.cwd))
    else:
        require_fixture_filesystem(args.root, symlinks=args.symlinks)


if __name__ == "__main__":
    main()
