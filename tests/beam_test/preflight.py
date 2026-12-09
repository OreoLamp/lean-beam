# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check the prerequisites shared by focused runtime runners."""

import argparse
import os
import tempfile
from pathlib import Path

if __package__:
    from .json_wire import decode_json
    from .test_env import selected_elan_home
else:
    from json_wire import decode_json
    from test_env import selected_elan_home

# Toolchain markers, relative to the checkout. Slow stages and admits both selectors.
REPO_TOOLCHAIN_MARKER = "lean-toolchain"
FIXTURE_TOOLCHAIN_MARKER = "tests/save_olean_project/lean-toolchain"
SLOW_TOOLCHAIN_MARKERS = (REPO_TOOLCHAIN_MARKER, FIXTURE_TOOLCHAIN_MARKER)


def read_selector(repo, marker):
    return (Path(repo) / marker).read_text(encoding="utf-8").strip()


def require_executable(path, recovery):
    if not path.is_file() or not os.access(path, os.X_OK):
        raise SystemExit(f"Missing executable {path}. {recovery}")


def _installation_targets(manifest, recovery):
    try:
        targets = decode_json(manifest.read_bytes())["components"]["targets"]
        if not isinstance(targets, list) or not all(
            isinstance(target, dict) and isinstance(target.get("toolchain"), str) for target in targets
        ):
            raise ValueError("expected a list of runtimes with toolchain selectors")
        return targets
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise SystemExit(f"Cannot read test installation {manifest}: {error}. {recovery}") from None


def _require_target(manifest, targets, selector, recovery):
    matching = [target for target in targets if target["toolchain"] == selector]
    if len(matching) != 1:
        raise SystemExit(f"{manifest} must declare exactly one runtime for {selector}. {recovery}")
    (target,) = matching
    try:
        for component in ("lean", "daemon"):
            require_executable(manifest.parent / target[component], recovery)
        plugin = manifest.parent / target["plugin"]
        if not plugin.is_file():
            raise SystemExit(f"Missing plugin {plugin} for {selector}. {recovery}")
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise SystemExit(f"Cannot read runtime {selector} from {manifest}: {error}. {recovery}") from None
    return target


def admit_installation(configured, selectors, executables, *, cwd=None):
    """Return the installation root and its admitted manifest records, indexed by selector."""
    selectors = tuple(dict.fromkeys(selectors))
    recovery = (
        "Set BEAM_TEST_INSTALLATION to a complete installation built for "
        f"{', '.join(selectors)}. See docs/TESTING.md#persistent-test-installations for persistent test installations. "
        "To run the Slow workflows with a temporary installation, use `python3 scripts/beam-test.py slow`."
    )
    if not configured:
        raise SystemExit(recovery)
    installation = ((cwd or Path.cwd()) / configured).resolve()
    for executable in executables:
        require_executable(installation / executable, recovery)
    manifest = installation / "manifest.json"
    targets = _installation_targets(manifest, recovery)
    return installation, {selector: _require_target(manifest, targets, selector, recovery) for selector in selectors}


def require_installation(configured, selectors, executables, *, cwd=None):
    root, _ = admit_installation(configured, selectors, executables, cwd=cwd)
    return root


def require_alternate_target(installation, selector):
    """Choose and validate the first manifest target distinct from the fixture's target."""
    manifest = installation / "manifest.json"
    recovery = (
        "Set BEAM_TEST_INSTALLATION to a complete installation containing the fixture "
        f"runtime for {selector} and a second runtime for a different toolchain."
    )
    targets = _installation_targets(manifest, recovery)
    alternate = next((target["toolchain"] for target in targets if target["toolchain"] != selector), None)
    if alternate is None:
        raise SystemExit(f"{manifest} lacks an alternate runtime for the wrapper drift case. {recovery}")
    _require_target(manifest, targets, alternate, recovery)
    return alternate


def require_pinned_sdk(toolchain_file):
    """Resolve the already-installed pinned SDK without invoking an Elan shim."""
    selector = toolchain_file.read_text(encoding="utf-8").strip()
    return admit_pinned_sdk(selector)


def elan_toolchain_directory(selector):
    return selector.replace("/", "--").replace(":", "---")


def admit_pinned_sdk(selector, source=None):
    """Validate one trimmed Elan selector and return its installed SDK directory."""
    if not selector:
        raise SystemExit("Missing pinned SDK selector. Set the fixture's lean-toolchain file to its exact selector.")
    recovery = f"Run `elan toolchain install {selector}` before running this fixture."
    store = selected_elan_home(source)
    if store is not None:
        normalized = elan_toolchain_directory(selector)
        for path in (store / "toolchains" / selector, store / "toolchains" / normalized):
            if path.is_dir():
                sdk = path.resolve()
                suffix = ".exe" if os.name == "nt" else ""
                binaries = [sdk / "bin" / f"{name}{suffix}" for name in ("lean", "lake")]
                invalid = [binary for binary in binaries if not binary.is_file() or not os.access(binary, os.X_OK)]
                if not invalid:
                    return sdk
                names = ", ".join(str(binary) for binary in invalid)
                raise SystemExit(f"Pinned SDK {selector} is incomplete; missing executable(s): {names}. {recovery}")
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
    alternate = commands.add_parser("alternate-target")
    alternate.add_argument("installation", type=Path)
    alternate.add_argument("selector")
    filesystem = commands.add_parser("filesystem")
    filesystem.add_argument("root", type=Path)
    filesystem.add_argument("--symlinks", action="store_true")
    args = parser.parse_args()
    if args.command == "installation":
        print(
            require_installation(
                os.environ.get("BEAM_TEST_INSTALLATION"), args.selector, args.executables, cwd=args.cwd
            )
        )
    elif args.command == "alternate-target":
        print(require_alternate_target(args.installation, args.selector))
    else:
        require_fixture_filesystem(args.root, symlinks=args.symlinks)


if __name__ == "__main__":
    main()
