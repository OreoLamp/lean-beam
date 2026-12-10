# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Admission of Lean SDKs and staged installations, and the one owner of platform executable names."""

import os
from pathlib import Path

from .env import selected_elan_home
from .json_wire import decode_json

# Toolchain markers, relative to the checkout. The multi-toolchain installation admits both.
REPO_TOOLCHAIN_MARKER = "lean-toolchain"
FIXTURE_TOOLCHAIN_MARKER = "tests/save_olean_project/lean-toolchain"


def exe(name):
    """The file name of executable `name` on this platform."""
    return name + (".exe" if os.name == "nt" else "")


def read_selector(repo, marker):
    return (Path(repo) / marker).read_text(encoding="utf-8").strip()


def elan_toolchain_directory(selector):
    return selector.replace("/", "--").replace(":", "---")


def require_executable(path, recovery):
    if not path.is_file() or not os.access(path, os.X_OK):
        raise SystemExit(f"Missing executable {path}. {recovery}")


def admit_pinned_sdk(selector, source=None):
    """Validate one trimmed Elan selector and return its installed SDK directory."""
    if not selector:
        raise SystemExit("Missing pinned SDK selector. Set the fixture's lean-toolchain file to its exact selector.")
    recovery = f"Run `elan toolchain install {selector}` before running this fixture."
    store = selected_elan_home(source)
    if store is not None:
        for path in (store / "toolchains" / selector, store / "toolchains" / elan_toolchain_directory(selector)):
            if path.is_dir():
                sdk = path.resolve()
                binaries = [sdk / "bin" / exe(name) for name in ("lean", "lake")]
                invalid = [binary for binary in binaries if not binary.is_file() or not os.access(binary, os.X_OK)]
                if not invalid:
                    return sdk
                names = ", ".join(str(binary) for binary in invalid)
                raise SystemExit(f"Pinned SDK {selector} is incomplete; missing executable(s): {names}. {recovery}")
    raise SystemExit(f"Missing pinned SDK {selector} in the host Elan store. {recovery}")


def admit(repo, marker, source=None):
    """The selector a checkout marker pins and its admitted SDK."""
    selector = read_selector(repo, marker)
    return selector, admit_pinned_sdk(selector, source)


def lean(sdk):
    return Path(sdk) / "bin" / exe("lean")


def lake(sdk):
    return Path(sdk) / "bin" / exe("lake")


def installation_targets(manifest, recovery):
    try:
        targets = decode_json(manifest.read_bytes())["components"]["targets"]
        if not isinstance(targets, list) or not all(
            isinstance(target, dict) and isinstance(target.get("toolchain"), str) for target in targets
        ):
            raise ValueError("expected a list of runtimes with toolchain selectors")
        return targets
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise SystemExit(f"Cannot read test installation {manifest}: {error}. {recovery}") from None


def admit_installation(root, selectors, executables):
    """An installation's manifest records for `selectors`, after checking each runtime exists."""
    recovery = f"Stage a complete installation for {', '.join(selectors)}."
    for executable in executables:
        require_executable(root / executable, recovery)
    manifest = root / "manifest.json"
    targets = installation_targets(manifest, recovery)
    admitted = {}
    for selector in dict.fromkeys(selectors):
        matching = [target for target in targets if target["toolchain"] == selector]
        if len(matching) != 1:
            raise SystemExit(f"{manifest} must declare exactly one runtime for {selector}. {recovery}")
        (target,) = matching
        for component in ("lean", "daemon"):
            require_executable(root / target[component], recovery)
        if not (root / target["plugin"]).is_file():
            raise SystemExit(f"Missing plugin {root / target['plugin']} for {selector}. {recovery}")
        admitted[selector] = target
    return admitted
