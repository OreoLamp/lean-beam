# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Environment policy for test launches. Explicit per-case overrides are applied last."""

import argparse
import atexit
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile


# Set in every owned environment. A legacy runner started under an aggregate keeps that owner's
# destinations; started directly, it owns a root of its own.
OWNED_ROOT = "BEAM_TEST_ENV_ROOT"

_STARTUP = frozenset({
    "BASH_ENV", "ENV", "PYTHONHOME", "PYTHONPATH", "PYTHONOPTIMIZE",
    "PYTHONPYCACHEPREFIX", "PYTHONUSERBASE", "PYTHONINSPECT", "PYTHONSAFEPATH",
    "PYTHONIOENCODING", "PYTHONUTF8", "PYTHONWARNINGS", "PYTHONDEVMODE",
    "PYTEST_ADDOPTS", "PYTEST_PLUGINS",
})
_SELECTORS = frozenset({
    "ELAN_TOOLCHAIN", "LEAN", "LEANC", "LEAN_PATH", "LEAN_SRC_PATH", "LEAN_SYSROOT",
    "LEAN_CC", "LEAN_AR", "LEAN_ABORT_ON_PANIC", "LAKE", "LAKE_HOME", "LAKE_OVERRIDE_LEAN",
    "LAKE_CACHE_DIR", "LAKE_ARTIFACT_CACHE",
})
_CLIENT_LOCATIONS = frozenset({
    "CODEX_HOME", "CLAUDE_HOME", "CLAUDE_CONFIG_DIR", "PI_CODING_AGENT_DIR",
    "OPENCODE_CONFIG", "OPENCODE_CONFIG_CONTENT", "OPENCODE_CONFIG_DIR", "VIBE_HOME",
})
_RUNTIME_OVERRIDES = frozenset({
    "BEAM_AGY_HOME", "BEAM_BIN_HOME", "BEAM_CLAUDE_MCP_CONFIG", "BEAM_HOME",
    "BEAM_INSTALL_ROOT", "BEAM_SESSION_ROOT", "BEAM_WRAPPER_PATH",
    "BEAM_REQUEST_ID", "BEAM_CONTROL_LOCK_TIMEOUT_MS", "BEAM_TIMEOUT",
    "BEAM_DEBUG_TEXT", "BEAM_PROGRESS", "BEAM_MCP_SERVER_TRACE",
})
_COMPILER_OVERRIDES = frozenset({
    "AR", "AS", "CC", "CXX", "CPPFLAGS", "CFLAGS", "CXXFLAGS", "LDFLAGS", "RANLIB",
})
_CONSTRUCTION_OVERRIDES = _SELECTORS | _CLIENT_LOCATIONS | _RUNTIME_OVERRIDES

_GIT_FIXTURE_CONFIG = {
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_COUNT": "1",
    "GIT_CONFIG_KEY_0": "core.hooksPath",
    "GIT_CONFIG_VALUE_0": os.devnull,
    "GIT_TEMPLATE_DIR": "",
    "GIT_OPTIONAL_LOCKS": "0",
    "GIT_TERMINAL_PROMPT": "0",
}


def git_fixture_environment(source):
    """Keep Git fixture commands bound to the repository and config selected by the test."""
    return {**{key: value for key, value in source.items() if not key.startswith("GIT_")},
            **_GIT_FIXTURE_CONFIG}


def require_unoptimized_python():
    if sys.flags.optimize:
        raise SystemExit("Beam tests require Python assertions. Remove -O and unset PYTHONOPTIMIZE.")


def startup_environment(source=None):
    """Keep the caller's environment except for shell and Python startup injection."""
    source = os.environ if source is None else source
    env = git_fixture_environment(source)
    for key in _STARTUP | {"CDPATH"}:
        env.pop(key, None)
    env.update(LC_ALL="en_US.UTF-8" if sys.platform == "darwin" else "C.UTF-8", PYTHONUTF8="1")
    return env


def prepare_legacy_python(phase="startup", *, overrides=None):
    """Guard legacy direct runners before they execute a case or launch any children.

    `startup` only removes startup injection. A runner that launches Beam, Lake or the installer
    declares `execution` or `construction` and reapplies that phase at entry. An aggregate root
    provides an existing TMPDIR in which the leaf can allocate its own root.
    """
    require_unoptimized_python()
    if os.name == "posix":
        os.umask(0o022)
    startup = startup_environment()
    if phase == "startup":
        env = _with_overrides(startup, overrides)
    elif phase in ("execution", "construction"):
        root = Path(tempfile.mkdtemp(prefix="beam-test-env-")).resolve()
        atexit.register(shutil.rmtree, root)
        prepare = (prepare_execution_environment if phase == "execution"
                   else prepare_construction_environment)
        env = prepare(root, startup, overrides=overrides)
    else:
        raise ValueError(f"unknown test environment phase: {phase!r}")
    os.environ.clear()
    os.environ.update(env)
    # `tempfile` caches its directory on first use; later temporary files belong to the root.
    tempfile.tempdir = None


def _with_overrides(env, overrides):
    for key, value in (overrides or {}).items():
        if value is None:
            env.pop(key, None)
        else:
            env[key] = str(value)
    return env


def construction_environment(source=None, *, overrides=None):
    """Keep host tool discovery, compiler/linker flags, and OS settings for construction."""
    env = {
        key: value for key, value in startup_environment(source).items()
        if key not in _CONSTRUCTION_OVERRIDES
        and not key.startswith("LEAN_BEAM_")
    }
    # Lake's default can be inside the selected SDK. A cache test can opt in with an owned path.
    env["LAKE_ARTIFACT_CACHE"] = "false"
    return _with_overrides(env, overrides)


def _owned_paths(root):
    root = Path(root)
    if not root.is_absolute():
        raise ValueError(f"test environment root must be absolute: {root}")
    # Installer defaults follow the fake home, even when an individual case changes HOME again.
    home, temp = root / "home", root / "tmp"
    paths = {
        "HOME": home, "USERPROFILE": home,
        "XDG_CONFIG_HOME": home / ".config", "XDG_DATA_HOME": home / ".local/share",
        "XDG_CACHE_HOME": home / ".cache", "XDG_STATE_HOME": home / ".local/state",
        "XDG_RUNTIME_DIR": root / "run",
        "APPDATA": home / "AppData/Roaming", "LOCALAPPDATA": home / "AppData/Local",
        "TMPDIR": temp, "TMP": temp, "TEMP": temp,
        "LAKE_CACHE_DIR": root / "lake-cache",
    }
    if os.name == "nt":
        drive, tail = os.path.splitdrive(home)
        paths.update(HOMEDRIVE=drive, HOMEPATH=tail)
    return {key: str(path) for key, path in paths.items()}


def selected_elan_home(source=None):
    """Find an existing host SDK store before switching HOME. Never create it."""
    source = os.environ if source is None else source
    if explicit := source.get("ELAN_HOME"):
        return Path(explicit).resolve()
    home = source.get("USERPROFILE" if os.name == "nt" else "HOME")
    if home:
        for path in (Path(home) / ".elan",
                     Path(source.get("XDG_DATA_HOME") or Path(home) / ".local/share") / "elan"):
            if path.is_dir():
                return path.resolve()
    return None


def _prepare_owned_environment(root, source, *, execution, overrides):
    source = os.environ if source is None else source
    env = construction_environment(source)
    if execution:
        for key in _COMPILER_OVERRIDES:
            env.pop(key, None)
    if elan_home := selected_elan_home(source):
        env["ELAN_HOME"] = str(elan_home)
    env.update(_owned_paths(root))
    env[OWNED_ROOT] = str(root)
    for key in ("HOME", "TMPDIR", "XDG_RUNTIME_DIR", "LAKE_CACHE_DIR"):
        Path(env[key]).mkdir(mode=0o700, parents=True, exist_ok=True)
    return _with_overrides(env, overrides)


def prepare_construction_environment(root, source=None, *, overrides=None):
    """Keep construction inputs and redirect mutable defaults under the owned root."""
    return _prepare_owned_environment(root, source, execution=False, overrides=overrides)


def prepare_execution_environment(root, source=None, *, overrides=None):
    """Prepare an owned environment without unrelated host compiler inputs."""
    return _prepare_owned_environment(root, source, execution=True, overrides=overrides)


def _write_shell_delta(before, after):
    """Encode the changed assignments without asking Bash to evaluate generated text."""
    for key in sorted(before.keys() | after.keys()):
        if before.get(key) == after.get(key):
            continue
        if not re.fullmatch(r"[a-zA-Z_][a-zA-Z_0-9]*", key):
            raise ValueError(f"unsupported shell environment name: {key!r}")
        values = ("set", key, after[key]) if key in after else ("unset", key)
        sys.stdout.buffer.write(os.fsencode("\0".join(values) + "\0"))
    sys.stdout.buffer.write(b"done\0")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("phase", choices=("startup", "construction", "execution"))
    parser.add_argument("root", nargs="?", type=Path)
    args = parser.parse_args(argv)
    if args.phase == "startup":
        if args.root is not None:
            parser.error("startup does not take an owned root")
        after = startup_environment()
    elif args.phase == "execution":
        if args.root is None:
            parser.error("execution requires an owned root")
        after = prepare_execution_environment(args.root)
    elif args.root is not None:
        after = prepare_construction_environment(args.root)
    else:
        after = construction_environment()
    _write_shell_delta(os.environ, after)


if __name__ == "__main__":
    main()
