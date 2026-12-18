# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The environment test processes see. This is the only module that reads `os.environ`.

A child never inherits the host environment wholesale. `case_environment` builds it from an
allowlist of host variables (OS essentials and tool discovery) plus values the harness owns: a
home, temporary and cache directories under the case's root, and the selected SDK store. Anything
else a developer has set, such as `BEAM_SESSION_ROOT`, `LEAN_PATH` or a client home, cannot reach
the child unless the case passes it explicitly.
"""

import os
import sys
from pathlib import Path

# Set per case by `guards`; a child keeps it so a leaked orphan is found where no subreaper adopts it.
CASE_MARKER = "BEAM_TEST_CASE_MARKER"
# Developer inputs to `beam-test`, read once at its start and then passed explicitly.
SCRATCH_ROOT = "BEAM_TEST_TMP_ROOT"
# Set by `beam-test --forbid-host-skips` for retiring callers, which read it through `legacy`.
FORBID_HOST_SKIPS = "BEAM_TEST_FORBID_HOST_SKIPS"

# Host variables every child keeps: OS essentials and executable discovery.
_HOST = frozenset(
    {
        "PATH",
        "LANG",
        "LANGUAGE",
        "TERM",
        "TZ",
        "USER",
        "LOGNAME",
        CASE_MARKER,
        # Windows process essentials; Python, Lean and Git fail without some of them.
        "SYSTEMROOT",
        "SYSTEMDRIVE",
        "WINDIR",
        "COMSPEC",
        "PATHEXT",
        "PROGRAMDATA",
        "PROGRAMFILES",
        "PROGRAMFILES(X86)",
        "PROGRAMW6432",
        "COMMONPROGRAMFILES",
        "COMMONPROGRAMFILES(X86)",
        "NUMBER_OF_PROCESSORS",
        "PROCESSOR_ARCHITECTURE",
        "OS",
        "USERNAME",
        "USERDOMAIN",
        "COMPUTERNAME",
        # The MinGW-w64 headers `lakefile.lean` requires to build Beam on Windows, which cases do too.
        "BEAM_NATIVE_CLANG_RESOURCE_DIR",
        "BEAM_NATIVE_SYSTEM_INCLUDE_DIRS",
    }
)
# Construction also keeps the host's compiler, linker and platform SDK selection.
_CONSTRUCTION = frozenset(
    {
        "CC",
        "CXX",
        "AR",
        "AS",
        "RANLIB",
        "CFLAGS",
        "CXXFLAGS",
        "CPPFLAGS",
        "LDFLAGS",
        "LIBRARY_PATH",
        "C_INCLUDE_PATH",
        "CPLUS_INCLUDE_PATH",
        "PKG_CONFIG_PATH",
        "LD_LIBRARY_PATH",
        "SDKROOT",
        "DEVELOPER_DIR",
        "MACOSX_DEPLOYMENT_TARGET",
        # Bounds Lake's parallel compiler processes on hosts with little memory.
        "LEAN_NUM_THREADS",
    }
)
# Shell, Python and uv startup injection, dropped at the launch boundary (`scripts/beam-test.py`).
_STARTUP = frozenset(
    {
        "BASH_ENV",
        "BASHOPTS",
        "CDPATH",
        "ENV",
        "SHELLOPTS",
        "PYTHONHOME",
        "PYTHONPATH",
        "PYTHONOPTIMIZE",
        "PYTHONPYCACHEPREFIX",
        "PYTHONUSERBASE",
        "PYTHONINSPECT",
        "PYTHONSAFEPATH",
        "PYTHONIOENCODING",
        "PYTHONSTARTUP",
        "PYTHONUTF8",
        "PYTHONWARNINGS",
        "PYTHONDEVMODE",
        "PYTEST_ADDOPTS",
        "PYTEST_PLUGINS",
        "UV_PROJECT_ENVIRONMENT",
        "UV_PROJECT",
        "UV_WORKING_DIR",
        "UV_CONFIG_FILE",
        "UV_ENV_FILE",
        "UV_NO_PROJECT",
        "UV_ISOLATED",
        "VIRTUAL_ENV",
    }
)
# Git fixture commands stay bound to the repository and config the case selects.
_GIT = {
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_COUNT": "1",
    "GIT_CONFIG_KEY_0": "core.hooksPath",
    "GIT_CONFIG_VALUE_0": os.devnull,
    "GIT_TEMPLATE_DIR": "",
    "GIT_OPTIONAL_LOCKS": "0",
    "GIT_TERMINAL_PROMPT": "0",
}
_LOCALE = {"LC_ALL": "en_US.UTF-8" if sys.platform == "darwin" else "C.UTF-8", "PYTHONUTF8": "1"}


def host():
    """A copy of this process's environment."""
    return dict(os.environ)


def setting(name):
    """A developer input to `beam-test`, or None when unset or empty."""
    return os.environ.get(name) or None


def require_unoptimized_python():
    if sys.flags.optimize:
        raise SystemExit("Beam tests require Python assertions. Remove -O and unset PYTHONOPTIMIZE.")


def apply_overrides(env, overrides):
    """Apply a case's explicit settings; `None` removes a variable."""
    for key, value in (overrides or {}).items():
        if value is None:
            env.pop(key, None)
        else:
            env[key] = str(value)
    return env


def startup_environment(source=None):
    """The caller's environment without shell, Python and uv startup injection: the launch boundary."""
    source = host() if source is None else source
    env = {key: value for key, value in source.items() if key not in _STARTUP and not key.startswith("GIT_")}
    return {**env, **_GIT, **_LOCALE}


def selected_elan_home(source=None):
    """The host SDK store, found before HOME is replaced. Never created here."""
    source = host() if source is None else source
    if explicit := source.get("ELAN_HOME"):
        return Path(explicit).resolve()
    home = source.get("USERPROFILE" if os.name == "nt" else "HOME")
    if home:
        for path in (Path(home) / ".elan", Path(source.get("XDG_DATA_HOME") or Path(home) / ".local/share") / "elan"):
            if path.is_dir():
                return path.resolve()
    return None


def owned_paths(root):
    """The home, temporary and cache directories a case owns under `root`."""
    root = Path(root)
    if not root.is_absolute():
        raise ValueError(f"test environment root must be absolute: {root}")
    home, temp = root / "home", root / "tmp"
    paths = {
        "HOME": home,
        "USERPROFILE": home,
        "XDG_CONFIG_HOME": home / ".config",
        "XDG_DATA_HOME": home / ".local/share",
        "XDG_CACHE_HOME": home / ".cache",
        "XDG_STATE_HOME": home / ".local/state",
        "XDG_RUNTIME_DIR": root / "run",
        "APPDATA": home / "AppData/Roaming",
        "LOCALAPPDATA": home / "AppData/Local",
        "TMPDIR": temp,
        "TMP": temp,
        "TEMP": temp,
        "LAKE_CACHE_DIR": root / "lake-cache",
    }
    if os.name == "nt":
        drive, tail = os.path.splitdrive(home)
        paths.update(HOMEDRIVE=drive, HOMEPATH=tail)
    return {key: str(path) for key, path in paths.items()}


def _owned_environment(root, keep, source):
    source = host() if source is None else source
    env = {key: value for key, value in source.items() if key.upper() in keep}
    env.update(_GIT)
    env.update(_LOCALE)
    if elan_home := selected_elan_home(source):
        env["ELAN_HOME"] = str(elan_home)
    env.update(owned_paths(root))
    # Off for every project that does not enable Lake's artifact cache in its own configuration.
    env["LAKE_ARTIFACT_CACHE"] = "false"
    return env


def _create(env, keys):
    for key in keys:
        Path(env[key]).mkdir(mode=0o700, parents=True, exist_ok=True)


def case_environment(root, owned=None, *, source=None):
    """A child's environment: allowlisted host variables, then owned paths under `root`, then `owned`.

    Lake's artifact cache is off and its cache directory is owned and empty, so a fixture project
    builds every artifact itself and a cached copy cannot stand in for one Beam wrote.
    """
    env = _owned_environment(root, _HOST, source)
    _create(env, ("HOME", "TMPDIR", "XDG_RUNTIME_DIR", "LAKE_CACHE_DIR"))
    return apply_overrides(env, owned)


def build_environment(root, owned=None, *, source=None):
    """A construction child's environment (`lake build`, staging): owned paths as for a case, plus
    the host's compiler and platform SDK selection, and Lake's own cache directory.

    Beam's `lakefile.lean` enables Lake's artifact cache, which `LAKE_ARTIFACT_CACHE` does not override.
    With an owned `LAKE_CACHE_DIR` every build would start from an empty cache and copy every
    artifact into it (about 2 GB). Lake's default cache is scoped to the building toolchain and is
    the one the developer's own builds of the checkout fill, so an unchanged build copies nothing.
    """
    env = _owned_environment(root, _HOST | _CONSTRUCTION, source)
    del env["LAKE_CACHE_DIR"]
    _create(env, ("HOME", "TMPDIR", "XDG_RUNTIME_DIR"))
    return apply_overrides(env, owned)
