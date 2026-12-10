# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Author: Emilio J. Gallego Arias

"""Check the shell registry reader, its suite consumers, and installer policy without building Lean."""

import os
import shlex
import shutil
import subprocess
from pathlib import Path

import pytest
from beam_test.legacy import startup_environment

pytestmark = pytest.mark.unit

ROOT = Path(__file__).resolve().parents[2]
PINNED = "leanprover/lean4:v99.2.0-rc1"
STABLE = "leanprover/lean4:v99.1.2"
PINNED_LINE = "leanprover/lean4:v99.2"
STABLE_LINE = "leanprover/lean4:v99.1"
CONSUMERS = ["test-beam-install.sh", "test-beam-toolchain-compat.sh"]
REGISTRIES = [
    ("validated-lean-toolchains", "validated Lean toolchain"),
    ("compatible-lean-release-lines", "compatible Lean release-line"),
]
# Stops setup at its first command, so valid inputs never build Lean or install Beam.
# The marker path is written into the stub: the suite's environment policy drops ambient variables.
GUARD = '#!/bin/sh\nprintf "%s\\n" "$0" >> {marker}\nexit 77\n'


def executable(path, text):
    path.write_text(text, encoding="utf-8")
    path.chmod(0o755)


def checked_in_policy():
    registries = {name: (ROOT / name).read_text(encoding="utf-8") for name, _ in REGISTRIES}
    return registries, (ROOT / "lean-toolchain").read_text(encoding="utf-8").strip()


# Shell registry reader


def read_registry(tmp_path, contents):
    registry = tmp_path / "supported toolchains"
    if contents is not None:
        registry.write_bytes(contents.encode("utf-8"))
    return subprocess.run(
        [
            "bash",
            "-c",
            'set -euo pipefail; . "$1"; beam_test_read_registry_entries "$2"',
            "registry-test",
            ROOT / "tests/lib/toolchain-registry.sh",
            registry,
        ],
        cwd=tmp_path,
        env=startup_environment(),
        capture_output=True,
        timeout=10,
        check=False,
    )


@pytest.mark.parametrize(
    ("contents", "expected"),
    [
        *(
            pytest.param(
                newline.join(
                    ["  # selected releases", "", f" \t{PINNED} \t", "\t# stable line", f"  {STABLE}  ", " \t", ""]
                ),
                [PINNED, STABLE],
                id=f"padded-{name}",
            )
            for name, newline in [("lf", "\n"), ("crlf", "\r\n")]
        ),
        pytest.param(f"{PINNED}\n  {STABLE}  ", [PINNED, STABLE], id="unterminated-last-entry"),
        pytest.param(f"{PINNED}\r\n{STABLE}\r\n", [PINNED, STABLE], id="crlf-entries"),
        pytest.param("", [], id="empty"),
        pytest.param(" \t\r\n\t# no releases\r\n", [], id="comment-only"),
        pytest.param(
            "\n".join(entries := [STABLE, PINNED, STABLE, "invalid toolchain", PINNED + " # inline comment"]) + "\n",
            entries,
            id="order-duplicates-and-invalid-entries-reach-policy",
        ),
    ],
)
def test_reader_emits_exact_entries(tmp_path, contents, expected):
    result = read_registry(tmp_path, contents)
    assert (result.returncode, result.stderr) == (0, b""), result.stderr
    assert result.stdout == "".join(entry + "\n" for entry in expected).encode("utf-8")


def test_missing_registry_fails_without_entries(tmp_path):
    result = read_registry(tmp_path, None)
    assert result.returncode != 0
    assert result.stdout == b""
    assert b"supported toolchains" in result.stderr


# Suite consumers of the reader


def run_consumer(tmp_path, script, contents=None, *, partial_read_failure=False):
    shutil.copytree(ROOT / "tests/lib", tmp_path / "tests/lib")
    # The shell adapter reaches the harness through `tests/beam_test/legacy.py`.
    shutil.copytree(
        ROOT / "tests/beam_test", tmp_path / "tests/beam_test", ignore=shutil.ignore_patterns("__pycache__")
    )
    shutil.copyfile(ROOT / "tests" / script, tmp_path / "tests" / script)
    (tmp_path / "scripts").mkdir()
    shutil.copyfile(ROOT / "scripts/shared-lib.sh", tmp_path / "scripts/shared-lib.sh")
    if contents is not None:
        (tmp_path / "validated-lean-toolchains").write_bytes(contents.encode("utf-8"))
    stubs = tmp_path / "bin"
    stubs.mkdir()
    marker = tmp_path / "setup-called"
    for command in ["mktemp", "lake"]:
        executable(stubs / command, GUARD.format(marker=shlex.quote(str(marker))))
    if partial_read_failure:
        executable(
            stubs / "awk", f'#!/bin/sh\nprintf "%s\\n" "{PINNED}"\necho "injected registry read failure" >&2\nexit 23\n'
        )
    env = startup_environment()
    env.pop("BEAM_TOOLCHAIN_COMPAT_TIMEOUT", None)
    env.update(PATH=str(stubs) + os.pathsep + env["PATH"])
    result = subprocess.run(
        ["bash", tmp_path / "tests" / script, STABLE],
        cwd=tmp_path,
        env=env,
        capture_output=True,
        timeout=10,
        check=False,
    )
    return result, marker.exists()


@pytest.mark.parametrize("script", CONSUMERS)
def test_missing_registry_stops_consumer_before_setup(tmp_path, script):
    result, setup_called = run_consumer(tmp_path, script)
    assert result.returncode == 1, result.stderr
    assert b"failed to read validated Lean toolchain registry" in result.stderr
    assert result.stdout == b""
    assert not setup_called


@pytest.mark.parametrize("script", CONSUMERS)
def test_partial_reader_failure_stops_consumer_before_setup(tmp_path, script):
    result, setup_called = run_consumer(tmp_path, script, PINNED + "\n", partial_read_failure=True)
    assert result.returncode == 1, result.stderr
    assert b"injected registry read failure" in result.stderr
    assert result.stdout == b""
    assert not setup_called


@pytest.mark.parametrize("script", CONSUMERS)
def test_unlisted_toolchain_does_not_count_as_a_read_failure(tmp_path, script):
    result, setup_called = run_consumer(tmp_path, script, PINNED + "\n")
    assert result.returncode == 77, result.stderr
    assert b"could not allocate scratch" in result.stderr
    assert b"failed to read validated Lean toolchain registry" not in result.stderr
    assert setup_called


# Installer planning


def run_installer(
    tmp_path, *, registries=None, missing=None, partial_failure=None, args=("--all-validated",), pinned=PINNED
):
    (tmp_path / "scripts").mkdir()
    for name in ["install-beam.sh", "install-lib.sh", "install-locations.sh", "install-mcp.sh", "shared-lib.sh"]:
        shutil.copyfile(ROOT / "scripts" / name, tmp_path / "scripts" / name)
    (tmp_path / "lean-toolchain").write_text(pinned + "\n", encoding="utf-8")
    entries = {
        "validated-lean-toolchains": f"{PINNED}\n{STABLE}\n",
        "compatible-lean-release-lines": f"{PINNED_LINE}\n{STABLE_LINE}\n",
        **(registries or {}),
    }
    for name, contents in entries.items():
        if name != missing:
            (tmp_path / name).write_bytes(contents.encode("utf-8"))

    stubs = tmp_path / "bin"
    stubs.mkdir()
    marker = tmp_path / "setup-called"
    # No write approval is given. Guard setup and build commands against accidental execution.
    for command in ["elan", "lake", "mkdir", "mktemp"]:
        executable(stubs / command, GUARD.format(marker=shlex.quote(str(marker))))
    env = startup_environment()
    env.update(
        PATH=str(stubs) + os.pathsep + env["PATH"],
        HOME=str(tmp_path / "home"),
        BEAM_BIN_HOME=str(tmp_path / "commands"),
        BEAM_INSTALL_ROOT=str(tmp_path / "install"),
        BEAM_REGISTRY_SETUP_MARKER=str(marker),
    )
    if partial_failure:
        env.update(
            BEAM_REGISTRY_FAIL_PATH=str(tmp_path / partial_failure),
            BEAM_REGISTRY_REAL_AWK=shutil.which("awk"),
            BEAM_REGISTRY_PARTIAL_ENTRY=PINNED if partial_failure == "validated-lean-toolchains" else PINNED_LINE,
        )
        executable(
            stubs / "awk",
            "#!/usr/bin/env bash\n"
            'if [ "${!#}" = "$BEAM_REGISTRY_FAIL_PATH" ]; then\n'
            '  printf "%s\\n" "$BEAM_REGISTRY_PARTIAL_ENTRY"\n'
            '  echo "injected registry read failure" >&2\n  exit 23\nfi\n'
            'exec "$BEAM_REGISTRY_REAL_AWK" "$@"\n',
        )
    result = subprocess.run(
        ["bash", tmp_path / "scripts/install-beam.sh", *args],
        cwd=tmp_path,
        env=env,
        input=b"",
        capture_output=True,
        timeout=10,
        check=False,
    )
    assert result.stdout == b""
    assert not marker.exists(), result.stderr
    for name in ["home", "commands", "install", ".lake"]:
        assert not (tmp_path / name).exists(), result.stderr
    return result


def assert_read_failure_stops_planning(result, name, label):
    assert result.returncode == 1, result.stderr
    assert f"failed to read {label} registry".encode() in result.stderr
    assert f"restore {name} from the same Beam revision or fix its read permissions".encode() in result.stderr
    assert b"Install Plan" not in result.stderr


def assert_reaches_confirmation(result):
    assert result.returncode == 1, result.stderr
    assert b"Install Plan" in result.stderr
    assert b"refusing to install without confirmation" in result.stderr


@pytest.mark.parametrize(("name", "label"), REGISTRIES)
def test_missing_registry_stops_install_planning(tmp_path, name, label):
    assert_read_failure_stops_planning(run_installer(tmp_path, missing=name), name, label)


@pytest.mark.parametrize(("name", "label"), REGISTRIES)
def test_partial_read_stops_install_planning(tmp_path, name, label):
    result = run_installer(tmp_path, partial_failure=name)
    assert b"injected registry read failure" in result.stderr
    assert_read_failure_stops_planning(result, name, label)


@pytest.mark.parametrize("newline", ["\n", "\r\n"], ids=["lf", "crlf"])
def test_formatted_registries_reach_confirmation_without_writing(tmp_path, newline):
    registries = {
        "validated-lean-toolchains": newline.join(["  # exact releases", "", f" \t{PINNED}\t ", f"  {STABLE}  "]),
        "compatible-lean-release-lines": newline.join(
            ["\t# release lines", f"  {PINNED_LINE}  ", f" \t{STABLE_LINE}\t "]
        ),
    }
    result = run_installer(tmp_path, registries=registries)
    assert_reaches_confirmation(result)
    assert result.stderr.index(PINNED.encode()) < result.stderr.index(STABLE.encode())
    assert b"failed to read" not in result.stderr


@pytest.mark.parametrize(
    ("name", "contents", "expected"),
    [
        ("validated-lean-toolchains", "invalid toolchain\n", "invalid validated Lean toolchain"),
        (
            "validated-lean-toolchains",
            "leanprover/lean4:v4.34.0-rc01\n",
            "invalid validated Lean toolchain: leanprover/lean4:v4.34.0-rc01",
        ),
        ("validated-lean-toolchains", f"{PINNED}\n{PINNED}\n", "duplicate validated Lean toolchain"),
        ("compatible-lean-release-lines", "invalid line\n", "invalid compatible Lean release line"),
        ("compatible-lean-release-lines", f"{PINNED_LINE}\n{PINNED_LINE}\n", "duplicate compatible Lean release line"),
    ],
)
def test_invalid_and_duplicate_entries_fail_policy_checks(tmp_path, name, contents, expected):
    result = run_installer(tmp_path, registries={name: contents})
    assert result.returncode == 1, result.stderr
    assert expected.encode() in result.stderr
    assert b"failed to read" not in result.stderr
    assert b"Install Plan" not in result.stderr


RETIRED = [
    f"leanprover/lean4:v4.{minor}.{suffix}"
    for minor, suffixes in [
        (26, ["0"]),
        (28, ["0", "1", "0-rc1"]),
        (29, ["0", "1", "0-rc1"]),
        (30, ["0", "1", "0-rc2"]),
        (31, ["0", "1", "0-rc1"]),
        (32, ["0", "1", "2", "0-rc1"]),
        (33, ["0", "1", "2", "0-rc1"]),
    ]
    for suffix in suffixes
]


@pytest.mark.parametrize("toolchain", RETIRED)
def test_retired_toolchain_is_rejected_by_checked_in_policy(tmp_path, toolchain):
    registries, pinned = checked_in_policy()
    result = run_installer(tmp_path, registries=registries, pinned=pinned, args=("--toolchain", toolchain))
    assert result.returncode == 1, result.stderr
    assert f"unsupported Lean toolchain requested for install: {toolchain}".encode() in result.stderr
    assert b"Install Plan" not in result.stderr


def test_release_line_variant_reaches_confirmation_without_writing(tmp_path):
    toolchain = STABLE_LINE + ".0-rc1"
    result = run_installer(tmp_path, args=("--toolchain", toolchain))
    assert_reaches_confirmation(result)
    assert f"{toolchain} (release-line compatible)".encode() in result.stderr
    assert b"unsupported Lean toolchain" not in result.stderr


@pytest.mark.parametrize("patch", ["0", "1", "2", "0-rc1"])
def test_minimum_release_variant_reaches_confirmation_without_writing(tmp_path, patch):
    registries, pinned = checked_in_policy()
    toolchain = f"leanprover/lean4:v4.34.{patch}"
    result = run_installer(tmp_path, registries=registries, pinned=pinned, args=("--toolchain", toolchain))
    assert_reaches_confirmation(result)
    assert toolchain.encode() in result.stderr
    assert b"unsupported Lean toolchain" not in result.stderr


def test_default_install_requires_confirmation_without_writing(tmp_path):
    result = run_installer(tmp_path, args=())
    assert_reaches_confirmation(result)
    assert PINNED.encode() in result.stderr
    assert STABLE.encode() not in result.stderr
