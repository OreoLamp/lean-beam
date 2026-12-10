# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Entry points that only retiring callers use, built on the harness's single owners.

The callers are the `FROZEN` Bash suites and `tests/fenced/` (deleted by T3-1), and the root
`tests/test-*.py` scripts and `tests/lib/` shims (deleted by T1-3 and T1-5). New tests and harness
modules must not import this module; delete each part with its last caller.

Bash reaches it as a script with `python3 -E -S`, so module scope imports nothing beyond the
standard library and `env`/`sdk`; `processes` (which needs psutil) is imported where it is used.
"""

import argparse
import os
import re
import socket
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path

if __package__:
    from . import env as _env
    from . import sdk as _sdk
    from .scratch import default_scratch_root, validate_scratch_root
else:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from beam_test import env as _env
    from beam_test import sdk as _sdk
    from beam_test.scratch import default_scratch_root, validate_scratch_root

startup_environment = _env.startup_environment
selected_elan_home = _env.selected_elan_home
apply_overrides = _env.apply_overrides
admit_pinned_sdk = _sdk.admit_pinned_sdk
require_executable = _sdk.require_executable
OWNED_ROOT = "BEAM_TEST_ENV_ROOT"


def prepare_execution_environment(root, source=None, *, overrides=None):
    env = _env.case_environment(root, source=source)
    env[OWNED_ROOT] = str(root)
    return apply_overrides(env, overrides)


def prepare_construction_environment(root, source=None, *, overrides=None):
    env = _env.build_environment(root, source=source)
    env[OWNED_ROOT] = str(root)
    return apply_overrides(env, overrides)


def construction_environment(source=None, *, overrides=None):
    """A construction environment without owned destinations, for a caller that adds its own."""
    with tempfile.TemporaryDirectory(prefix="beam-legacy-env-") as root:
        env = _env.build_environment(Path(root), source=source)
    for key in _env.owned_paths(Path(root)):
        env.pop(key, None)
    return apply_overrides(env, overrides)


def prepare_legacy_python():
    """Apply the startup policy for a legacy script that manages its own write destinations."""
    _env.require_unoptimized_python()
    if os.name == "posix":
        os.umask(0o022)
    _replace_environment(startup_environment())


def _replace_environment(values):
    os.environ.clear()
    os.environ.update(values)
    # `tempfile` caches its directory on first use; later temporary files belong to the root.
    tempfile.tempdir = None


@contextmanager
def legacy_python_environment(phase, *, overrides=None):
    """Own a legacy script's environment and restore the original afterwards."""
    prepare = {"execution": prepare_execution_environment, "construction": prepare_construction_environment}[phase]
    original = _env.host()
    prepare_legacy_python()
    try:
        with tempfile.TemporaryDirectory(prefix="beam-test-env-") as root:
            root = Path(root).resolve()
            _replace_environment(prepare(root, overrides=overrides))
            yield root
    finally:
        _replace_environment(original)


def scratch_base():
    return validate_scratch_root(_env.setting(_env.SCRATCH_ROOT) or default_scratch_root())


def host_skip(name, reason):
    """Print a host-skip line; refused when the caller's environment forbids host skips."""
    message = f"{name}: {' '.join(str(reason).split())}"
    if _env.setting("BEAM_TEST_FORBID_HOST_SKIPS") == "1" or any(
        (_env.setting(key) or "").lower() in {"1", "true"} for key in ("CI", "GITHUB_ACTIONS")
    ):
        raise SystemExit(f"host skip forbidden: {message}")
    print(f"host skip {message}", file=sys.stderr, flush=True)


def require_loopback():
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
    except OSError as error:
        raise SystemExit(
            f"Beam broker tests require IPv4 loopback TCP: {error}. Run on a host that permits local TCP listeners."
        ) from None


def link_for_test(source, destination, name):
    try:
        os.link(source, destination)
    except OSError as error:
        host_skip(name, f"choose scratch with hardlink support for {source} ({error})")
        return False
    return True


def require_pinned_sdk(toolchain_file):
    return admit_pinned_sdk(Path(toolchain_file).read_text(encoding="utf-8").strip())


def require_installation(configured, selectors, executables, *, cwd=None):
    recovery = f"Set BEAM_TEST_INSTALLATION to a complete installation built for {', '.join(selectors)}."
    if not configured:
        raise SystemExit(recovery)
    root = ((cwd or Path.cwd()) / configured).resolve()
    _sdk.admit_installation(root, selectors, executables)
    return root


def require_alternate_target(installation, selector):
    """The first manifest target distinct from the fixture's target."""
    targets = _sdk.installation_targets(installation / "manifest.json", "")
    alternate = next((target["toolchain"] for target in targets if target["toolchain"] != selector), None)
    if alternate is None:
        raise SystemExit(f"{installation / 'manifest.json'} lacks an alternate runtime for the wrapper drift case.")
    _sdk.admit_installation(installation, [alternate], [])
    return alternate


def require_fixture_filesystem(root, *, symlinks=False):
    try:
        with tempfile.TemporaryDirectory(dir=root, prefix="filesystem-probe-") as directory:
            sample = Path(directory) / "file"
            sample.write_bytes(b"Beam test fixture")
            if symlinks:
                (Path(directory) / "link").symlink_to(sample)
    except OSError as error:
        capability = "writable scratch with symlink support" if symlinks else "writable scratch"
        raise SystemExit(
            f"Test requires {capability} at {root}: {error}. Select a suitable BEAM_TEST_TMP_ROOT."
        ) from None


def process_is_running(pid):
    from beam_test.processes import _live

    return _live(pid) is not None


validate_scratch_base = validate_scratch_root
# Process helpers under their retired names; `processes` needs psutil, so they load on first use.
_PROCESS_NAMES = {"run_with_watchdog": "run", "run_json_command": "run_json", "InvalidJsonOutput": "InvalidJsonOutput"}


def __getattr__(name):
    if name in _PROCESS_NAMES:
        from beam_test import processes

        return getattr(processes, _PROCESS_NAMES[name])
    raise AttributeError(name)


def _write_shell_delta(before, after):
    """Encode changed assignments for `tests/lib/test-env.sh` without asking Bash to evaluate text."""
    out = sys.stdout.buffer
    for key in sorted(before.keys() | after.keys()):
        # Bash makes these readonly; `tests/lib/test-env.sh` un-exports them with `export -n`.
        if before.get(key) == after.get(key) or key in ("SHELLOPTS", "BASHOPTS"):
            continue
        if not re.fullmatch(r"[a-zA-Z_][a-zA-Z_0-9]*", key):
            raise ValueError(f"unsupported shell environment name: {key!r}")
        if key in after:
            value = os.fsencode(after[key]).replace(b"\\", b"\\\\").replace(b"\n", b"\\n")
            out.write(b"set\n" + key.encode("ascii") + b"\n" + value + b"\n")
        else:
            out.write(b"unset\n" + key.encode("ascii") + b"\n")
    out.write(b"done\n")


def _watchdog(args):
    import subprocess

    from beam_test.processes import UnsettledGroup, run

    command = args.argv[1:] if args.argv[:1] == ["--"] else args.argv
    if not command:
        raise SystemExit("legacy watchdog: a command is required after --")
    try:
        result = run(command, timeout=args.timeout)
    except subprocess.TimeoutExpired as error:
        sys.stdout.write(error.output or "")
        sys.stderr.write((error.stderr or "") + f"\nexternal watchdog expired after {args.timeout:g} seconds\n")
        return 124
    except UnsettledGroup as error:
        sys.stdout.write(error.result.stdout)
        sys.stderr.write(error.result.stderr + f"\nexternal watchdog: {error}\n")
        return 1
    sys.stdout.write(result.stdout)
    sys.stderr.write(result.stderr)
    return result.returncode if result.returncode >= 0 else 128 - result.returncode


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    environment = commands.add_parser("env")
    environment.add_argument("phase", choices=("startup", "construction", "execution", "scratch-base"))
    environment.add_argument("root", nargs="?", type=Path)
    skip = commands.add_parser("host-skip")
    skip.add_argument("name")
    skip.add_argument("reason")
    commands.add_parser("loopback")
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
    watchdog = commands.add_parser("watchdog")
    watchdog.add_argument("--timeout", type=float, required=True)
    watchdog.add_argument("argv", nargs=argparse.REMAINDER)
    args = parser.parse_args(argv)
    if args.command == "env":
        if args.phase == "scratch-base":
            try:
                print(validate_scratch_root(args.root or "/tmp"))
            except ValueError as error:
                parser.error(str(error))
            return 0
        if args.phase == "startup":
            after = startup_environment()
        elif args.root is None:
            if args.phase == "execution":
                parser.error("execution requires an owned root")
            after = construction_environment()
        elif args.phase == "execution":
            after = prepare_execution_environment(args.root)
        else:
            after = prepare_construction_environment(args.root)
        _write_shell_delta(_env.host(), after)
    elif args.command == "host-skip":
        host_skip(args.name, args.reason)
    elif args.command == "loopback":
        require_loopback()
    elif args.command == "installation":
        print(
            require_installation(_env.setting("BEAM_TEST_INSTALLATION"), args.selector, args.executables, cwd=args.cwd)
        )
    elif args.command == "alternate-target":
        print(require_alternate_target(args.installation, args.selector))
    elif args.command == "filesystem":
        require_fixture_filesystem(args.root, symlinks=args.symlinks)
    else:
        return _watchdog(args)
    return 0


if __name__ == "__main__":
    sys.exit(main())
