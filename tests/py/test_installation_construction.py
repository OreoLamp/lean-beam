# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Construction runs exactly the selected SDK and Lake, with a clean environment.

These are process contracts (which compiler and Lake run, with which environment), so they run
the checkout-built `beam-installation-construction-fixture` and the source installer against
stand-in SDKs. The construction rules themselves (digest, staging, refusal, finalize) are owned by
the Lean `installation.construction.*` cases and are not repeated here.

Construction is the phase that receives caller-chosen inputs, so every case starts from
`prepare_construction_environment`, which already removes Lean/Lake selectors, and then injects
the poisoned values it expects not to reach Lake.
"""

import json
import os
import subprocess

import pytest
from beam_test.host_skips import host_skip
from beam_test.json_wire import decode_json
from beam_test.test_env import apply_overrides, prepare_construction_environment

pytestmark = [
    pytest.mark.component,
    pytest.mark.skipif(os.name != "posix", reason="construction stand-ins are POSIX shell scripts"),
]

LAKE_VARIABLES = ["LAKE_HOME", "LEAN_PATH", "LEAN_SRC_PATH", "LEAN_CC", "LEAN_AR", "LEAN_ABORT_ON_PANIC"]
SELECTOR = "leanprover/lean4:v4.34.1"
FIXTURE_VERSION = "Lean (version 4.34.1, fixture platform)"
NO_SDK = f"elan selected no SDK directory for {SELECTOR}"


@pytest.fixture
def fixture_binary(checkout_binary):
    return checkout_binary("beam-installation-construction-fixture")


@pytest.fixture
def construction_env(tmp_path):
    return prepare_construction_environment(tmp_path / "construction-env")


def test_lake_receives_a_clean_environment(tmp_path, repo_sdk, fixture_binary, construction_env, capsys):
    """Inherited Lake/Lean variables never reach the selected Lake.

    A packaged SDK may install `bin/lake` as a launcher that sets `LEAN_CC` itself (Nix-patched
    toolchains). The values Lake observes through construction must therefore equal what the same
    launcher yields from a clean environment, and none may be the inherited sentinel.
    """
    sentinel = "unrelated-build-override"
    lakefile = (
        "import Lake\nopen Lake DSL\npackage construction_env\n"
        "script beamSharedRuntimeFiles do\n"
        '  let some observed ← IO.getEnv "BEAM_TEST_OBSERVED_ENV"\n'
        '    | throw <| IO.userError "missing BEAM_TEST_OBSERVED_ENV"\n'
        f"  let keys := {json.dumps(LAKE_VARIABLES)}\n"
        "  let values ← keys.mapM fun key => do\n"
        "    return (key, Lean.toJson (← IO.getEnv key))\n"
        "  IO.FS.writeFile observed (Lean.Json.mkObj values).compress\n"
        f"  IO.println {json.dumps(json.dumps(['lib/lean/fixture.lib']))}\n  return 0\n"
    )

    def observe(label, command, environment):
        workspace = tmp_path / label
        workspace.mkdir()
        (workspace / "lakefile.lean").write_text(lakefile, encoding="utf-8")
        observed = tmp_path / f"{label}.json"
        subprocess.run(
            command(workspace),
            env=apply_overrides(dict(environment), {"BEAM_TEST_OBSERVED_ENV": observed}),
            cwd=workspace,
            stdout=subprocess.DEVNULL,
            check=True,
            timeout=60,
        )
        return json.loads(observed.read_text(encoding="utf-8"))

    assert not set(LAKE_VARIABLES) & construction_env.keys()
    baseline = observe(
        "baseline", lambda _: [repo_sdk / "bin/lake", "script", "run", "beamSharedRuntimeFiles"], construction_env
    )
    polluted = apply_overrides(dict(construction_env), dict.fromkeys(LAKE_VARIABLES, sentinel))
    through_beam = observe("construction", lambda ws: [fixture_binary, "lake-environment", repo_sdk, ws], polluted)

    leaked = sorted(key for key, value in through_beam.items() if value == sentinel)
    assert not leaked, f"construction passed inherited values to Lake: {leaked}"
    assert through_beam == baseline, (
        f"construction changed Lake's environment: {through_beam} != SDK baseline {baseline}"
    )
    # An SDK launcher that sets a variable itself can mask an inherited value, so the check above
    # is weaker for it: record that instead of presenting the case as a full pass.
    masked = sorted(key for key, value in baseline.items() if value is not None)
    if masked:
        reason = f"the SDK sets {', '.join(masked)} before observation, which can mask an inherited value"
        with capsys.disabled():
            host_skip("construction-lake-environment", reason)
        pytest.skip(reason)


class StandIns:
    """One selected SDK, poisoned ambient commands, and a trace of everything they were asked."""

    def __init__(self, root, base_env):
        def write_command(path, body):
            path.write_text("#!/bin/sh\nset -eu\n" + body, encoding="utf-8")
            path.chmod(0o755)

        self.root = root
        self.sdk = root / "SDK with spaces"
        (self.sdk / "bin").mkdir(parents=True)
        (self.sdk / "lib/lean").mkdir(parents=True)
        alias = root / "SDK alias"
        alias.symlink_to(self.sdk, target_is_directory=True)
        commands = root / "commands"
        commands.mkdir()
        self.trace = root / "trace"
        self.trace.mkdir()

        poison = 'printf "%s %s\n" "$0" "$*" >> "$SDK_TRACE/ambient"\nexit 97\n'
        for name in ["lean", "lake"]:
            write_command(commands / name, poison)
        write_command(
            commands / "elan",
            """
if [ "${1-}" = --help ]; then exit 0; fi
printf '%s\n' "$@" > "$SDK_TRACE/elan"
printf '%s\n' "${LEAN_SYSROOT-<unset>}" > "$SDK_TRACE/elan-sysroot"
printf '%s\n' "$SDK_PREFIX"
if [ "$SDK_PREFIX_STATUS" != 0 ]; then
  echo 'fixture selected prefix failed' >&2
fi
exit "$SDK_PREFIX_STATUS"
""",
        )
        write_command(
            self.sdk / "bin/lean",
            """
printf '%s\n' "$@" >> "$SDK_TRACE/lean"
printf '%s\n' "${LEAN_SYSROOT-<unset>}" >> "$SDK_TRACE/lean-sysroot"
case "$1" in
  --version)
    printf '%s\n' "$SDK_VERSION"
    if [ "$SDK_VERSION_STATUS" != 0 ]; then echo 'fixture selected version failed' >&2; fi
    exit "$SDK_VERSION_STATUS"
    ;;
  --print-libdir) printf '%s\n' "$SDK_REAL/lib/lean" ;;
  --githash) printf '%s\n' c0123456789abcdef0123456789abcdef0123456 ;;
  *) exit 98 ;;
esac
""",
        )
        write_command(
            self.sdk / "bin/lake",
            """
if [ "$1" = --version ]; then
  printf '%s\n' "${LEAN_SYSROOT-<unset>}" > "$SDK_TRACE/lake-version-sysroot"
  printf '%s\n' 'fixture Lake 8.0'
  exit 0
fi
printf '%s\n' "$@" > "$SDK_TRACE/lake"
printf '%s\n' "${LEAN-<unset>}" "${LEAN_SYSROOT-<unset>}" > "$SDK_TRACE/lake-compiler"
for key in LAKE_HOME LEAN_PATH LEAN_SRC_PATH LEAN_CC LEAN_AR LEAN_ABORT_ON_PANIC; do
  if env | grep -q "^$key="; then
    echo "selected Lake inherited $key" >&2
    exit 98
  fi
done
case "$1" in
  build) exit "$SDK_BUILD_STATUS" ;;
  script) printf '%s\n' '["lib/lean/libfixture.so"]' ;;
  *) exit 98 ;;
esac
""",
        )
        # Poisoned ambient selectors: the selected SDK is the only thing that may be used.
        self.env = apply_overrides(
            dict(base_env),
            {
                "PATH": str(commands) + os.pathsep + base_env["PATH"],
                "LEAN": commands / "lean",
                "LEAN_SYSROOT": root / "poison-sysroot",
                "SDK_REAL": self.sdk,
                "SDK_PREFIX": alias,
                "SDK_TRACE": self.trace,
                "SDK_PREFIX_STATUS": "0",
                "SDK_VERSION": FIXTURE_VERSION,
                "SDK_VERSION_STATUS": "0",
                "SDK_BUILD_STATUS": "0",
                **dict.fromkeys(LAKE_VARIABLES, "unrelated-ambient-override"),
            },
        )

    def lines(self, name):
        return (self.trace / name).read_text(encoding="utf-8").splitlines()

    def run(self, command, overrides, cwd):
        return subprocess.run(
            command, cwd=cwd, env=apply_overrides(dict(self.env), overrides), capture_output=True, timeout=30
        )


@pytest.fixture
def stand_ins(tmp_path, construction_env):
    return StandIns(tmp_path.resolve() / "stand-ins", construction_env)


INSTALLER = """
source "$1"
dont_ask=1
prepared_repo_toolchain=leanprover/lean4:v4.34.1
runtime_artifacts_ready() { test -f "$SDK_TRACE/lake"; }
ensure_runtime_artifacts
"""

# label: (SDK overrides, exit status, stderr diagnostic or None, whether Lake runs)
INSTALLER_CASES = {
    "selected": ({}, 0, None, True),
    "missing prefix": ({"SDK_PREFIX": "{root}/missing"}, 1, NO_SDK, False),
    "empty prefix": ({"SDK_PREFIX": ""}, 1, NO_SDK, False),
    "selected SDK without Lake": ({}, 1, "SDK at {sdk} has no executable bin/lake", False),
    "failed prefix with valid stdout": ({"SDK_PREFIX_STATUS": "7"}, 7, "fixture selected prefix failed", False),
    "failed selected Lake": ({"SDK_BUILD_STATUS": "9"}, 9, None, True),
}


@pytest.mark.parametrize("label", INSTALLER_CASES)
def test_installer_resolves_the_pinned_frontend_and_runs_exactly_its_lake(label, stand_ins, pytestconfig, tmp_path):
    overrides, status, diagnostic, reaches_lake = INSTALLER_CASES[label]
    overrides = {key: value.format(root=stand_ins.root) for key, value in overrides.items()}
    if label == "selected SDK without Lake":
        (stand_ins.sdk / "bin/lake").unlink()
    installer = pytestconfig.rootpath / "scripts/install-beam.sh"

    result = stand_ins.run(["bash", "-c", INSTALLER, "bash", installer], overrides, tmp_path)

    assert not (stand_ins.trace / "ambient").exists(), "installer invoked ambient lean or lake"
    assert result.returncode == status, result
    if diagnostic is not None:
        assert os.fsencode(diagnostic.format(sdk=stand_ins.sdk)) in result.stderr, result
    assert stand_ins.lines("elan") == ["run", "--install", SELECTOR, "lean", "--print-prefix"]
    assert stand_ins.lines("elan-sysroot") == ["<unset>"]
    assert (stand_ins.trace / "lake").is_file() is reaches_lake, result
    if reaches_lake:
        assert stand_ins.lines("lake") == [
            "build",
            "Beam.LSP:shared",
            "beam-cli",
            "beam-daemon",
            "lean-beam-mcp",
            "beam-install-runtime",
        ]
        assert stand_ins.lines("lake-compiler") == [str(stand_ins.sdk / "bin/lean"), str(stand_ins.sdk)]


def target_sdk(stand_ins, fixture_binary, overrides=None):
    command = [fixture_binary, "target-sdk", SELECTOR, stand_ins.root]
    return stand_ins.run(command, overrides or {}, stand_ins.root)


def test_target_fingerprint_and_runtime_listing_use_the_selected_sdk(stand_ins, fixture_binary):
    result = target_sdk(stand_ins, fixture_binary)

    assert result.returncode == 0, result
    assert decode_json(result.stdout) == {
        "fingerprint": {
            "leanVersion": FIXTURE_VERSION,
            "leanPrefix": str(stand_ins.sdk),
            "leanLibDir": str(stand_ins.sdk / "lib/lean"),
            "lakeVersion": "fixture Lake 8.0",
            "compilerRevision": "c0123456789abcdef0123456789abcdef0123456",
        },
        "paths": ["lib/lean/libfixture.so"],
    }, result
    assert not (stand_ins.trace / "ambient").exists(), "target invoked ambient lean or lake"
    assert stand_ins.lines("elan") == ["run", SELECTOR, "lean", "--print-prefix"]
    assert stand_ins.lines("elan-sysroot") == ["<unset>"]
    assert stand_ins.lines("lean") == ["--version", "--print-libdir", "--githash"]
    assert stand_ins.lines("lean-sysroot") == ["<unset>"] * 3
    assert stand_ins.lines("lake-version-sysroot") == ["<unset>"]
    assert stand_ins.lines("lake") == ["script", "run", "beamSharedRuntimeFiles"]
    assert stand_ins.lines("lake-compiler") == [str(stand_ins.sdk / "bin/lean"), str(stand_ins.sdk)]


# label: (SDK overrides, stderr diagnostic)
TARGET_REJECTIONS = {
    "empty prefix": ({"SDK_PREFIX": ""}, "returned empty stdout"),
    "failed prefix with valid stdout": ({"SDK_PREFIX_STATUS": "7"}, "fixture selected prefix failed"),
    "missing selected compiler": ({}, "could not execute external process"),
    "empty selected version": ({"SDK_VERSION": ""}, "selected compiler command failed"),
    "failed version with valid stdout": ({"SDK_VERSION_STATUS": "9"}, "fixture selected version failed"),
    "wrong selected version": ({"SDK_VERSION": "Lean (version 4.35.0, fixture platform)"}, "name/version mismatch"),
}


@pytest.mark.parametrize("label", TARGET_REJECTIONS)
def test_unusable_selected_sdk_is_rejected_before_runtime_listing(label, stand_ins, fixture_binary):
    overrides, diagnostic = TARGET_REJECTIONS[label]
    if label == "missing selected compiler":
        (stand_ins.sdk / "bin/lean").unlink()

    result = target_sdk(stand_ins, fixture_binary, overrides)

    assert result.returncode != 0 and diagnostic.encode("utf-8") in result.stderr, result
    if label == "missing selected compiler":
        assert os.fsencode(stand_ins.sdk / "bin/lean") in result.stderr, result
    assert result.stdout == b"", result
    assert stand_ins.lines("elan") == ["run", SELECTOR, "lean", "--print-prefix"]
    assert stand_ins.lines("elan-sysroot") == ["<unset>"]
    assert not (stand_ins.trace / "ambient").exists(), "target invoked ambient lean or lake"
    assert not (stand_ins.trace / "lake").exists(), "rejected SDK reached runtime listing"
