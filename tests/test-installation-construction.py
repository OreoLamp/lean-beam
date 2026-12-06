#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""Validate complete construction records through a non-shipped library fixture."""

import hashlib
import json
import os
import shlex
import shutil
import subprocess
import tempfile
from pathlib import Path

from beam_test.fixture_files import link_for_test
from beam_test.host_skips import host_skip
from beam_test.json_wire import decode_json
from beam_test.test_env import legacy_python_environment

ROOT = Path(__file__).resolve().parent.parent
suffix = ".exe" if os.name == "nt" else ""
fixture = ROOT / ".lake/build/bin" / ("beam-installation-construction-test" + suffix)


def check_hardlinked_output():
    with tempfile.TemporaryDirectory(prefix="beam-staging-hardlink-") as temporary:
        directory = Path(temporary)
        cache = directory / "cache/artifacts/plugin"
        cache.parent.mkdir(parents=True)
        contents = bytes([0, 10, 13, 10, 26, 128, 255])
        cache.write_bytes(contents)
        source = directory / "build/plugin"
        source.parent.mkdir()
        if not link_for_test(cache, source, "construction-hardlinked-output"):
            return
        assert source.samefile(cache), (source, cache)
        assert source.stat().st_nlink == 2, (source, source.stat())
        staged = directory / "staged payload/runtimes/0/plugin"
        subprocess.run([fixture, "stage-output", source, staged], check=True, timeout=15)
        assert staged.read_bytes() == contents, staged
        assert not staged.samefile(source), (staged, source)
        assert staged.stat().st_nlink == 1, (staged, staged.stat())
        # A write to the staged copy must not change the build output or its cache alias.
        staged.write_bytes(b"changed staged output")
        assert source.read_bytes() == contents, source
        assert cache.read_bytes() == contents, cache
        assert source.samefile(cache), (source, cache)
        assert source.stat().st_nlink == 2, (source, source.stat())
    print("production staging preserves cache-linked inputs and creates an independent copy", flush=True)


def check(prefix, environment):
    with tempfile.TemporaryDirectory(prefix=prefix) as temporary:
        directory = Path(temporary)
        linked = directory / "linked-inventory"
        linked.mkdir()
        target = directory / "empty-link-target"
        target.mkdir()
        if os.name == "nt":
            subprocess.run(
                ["cmd", "/d", "/c", "mklink", "/J", linked / "extra", target],
                check=True,
                capture_output=True,
                timeout=15,
            )
        else:
            (linked / "extra").symlink_to(target, target_is_directory=True)
        (directory / "existing-construction-dir/.construction").mkdir(parents=True)
        (directory / "existing-construction-dir/.construction/sentinel").write_text("owned elsewhere")
        (directory / "existing-construction-file").mkdir()
        (directory / "existing-construction-file/.construction").write_text("not a directory")
        if os.name != "nt":
            (directory / "existing-construction-target").mkdir()
            (directory / "existing-construction-target/sentinel").write_text("link target")
            (directory / "existing-construction-link").mkdir()
            (directory / "existing-construction-link/.construction").symlink_to(
                directory / "existing-construction-target", target_is_directory=True
            )
            toolchain_lib = directory / "toolchain/lib/lean/Init"
            toolchain_lib.mkdir(parents=True)
            (toolchain_lib / "Prelude.olean").write_text("toolchain bytes")
            link_parent = directory / "discarded-build/lake-home/.lake/build/lib/lean"
            link_parent.mkdir(parents=True)
            (link_parent / "Init").symlink_to(toolchain_lib, target_is_directory=True)
            (directory / "build-output").mkdir()
            (directory / "build-output/linked-plugin").symlink_to("plugin")
        subprocess.run([fixture, directory], env=environment, check=True, timeout=90)
        if os.name != "nt":
            assert (toolchain_lib / "Prelude.olean").read_text() == "toolchain bytes"
        installation = directory / "one-target"
        assert (installation / "payload.bin").read_bytes() == bytes([0, 10, 13, 10, 26, 128, 255])
        manifest = json.loads((installation / "manifest.json").read_text(encoding="utf-8"))
        expected = {
            "LICENSE",
            "libexec/beam-cli",
            "libexec/lean-beam-mcp",
            "payload.bin",
            "runtimes/0/daemon",
            "runtimes/0/plugin",
            "runtimes/1/daemon",
            "runtimes/1/plugin",
        }
        assert {artifact["destination"] for artifact in manifest["artifacts"]} == expected
        for artifact in manifest["artifacts"]:
            assert artifact["source"] == artifact["destination"], artifact
            actual = hashlib.sha256((installation / artifact["destination"]).read_bytes()).hexdigest()
            assert actual == artifact["hash"], artifact


def sdk_for_lake_environment(environment):
    """Locate the SDK used by this test build for the clean-launcher baseline."""
    compiler = environment.get("LEAN", "lean")
    if not os.path.dirname(compiler):
        # Windows subprocess lookup does not use PATH from the supplied environment.
        found = shutil.which(compiler, path=environment.get("PATH", os.defpath))
        if found is None:
            raise FileNotFoundError(f"compiler not found on PATH: {compiler!r}")
        compiler = found
    prefix = subprocess.check_output(
        [compiler, "--print-prefix"], cwd=ROOT, env=environment, encoding="utf-8", timeout=15
    ).strip()
    assert prefix, "selected compiler returned no SDK prefix"
    return Path(prefix).resolve()


def check_lake_environment(sdk):
    """Beam must hand the selected Lake a clean environment, not erase the SDK's own launcher.

    A packaged SDK may install bin/lake as a launcher that sets LEAN_CC itself, as Nix-patched
    toolchains do. The contract is that inherited values never reach Lake, so the variables Lake
    observes through Beam must equal what the same launcher yields from a clean environment.
    """
    variables = ["LAKE_HOME", "LEAN_PATH", "LEAN_SRC_PATH", "LEAN_CC", "LEAN_AR", "LEAN_ABORT_ON_PANIC"]
    sentinel = "unrelated-build-override"
    with tempfile.TemporaryDirectory(prefix="beam-construction-env-") as temporary:
        directory = Path(temporary)
        library = "bin/fixture.lib" if os.name == "nt" else "lib/lean/fixture.lib"
        lakefile = (
            "import Lake\nopen Lake DSL\npackage construction_env\n"
            + "script beamSharedRuntimeFiles do\n"
            + '  let some observed ← IO.getEnv "BEAM_TEST_OBSERVED_ENV"\n'
            + '    | throw <| IO.userError "missing BEAM_TEST_OBSERVED_ENV"\n'
            + f"  let keys := {json.dumps(variables)}\n"
            + "  let values ← keys.mapM fun key => do\n"
            + "    return (key, Lean.toJson (← IO.getEnv key))\n"
            + "  IO.FS.writeFile observed (Lean.Json.mkObj values).compress\n"
            + f"  IO.println {json.dumps(json.dumps([library]))}\n  return 0\n"
        )

        def observe(label, command, environment):
            workspace = directory / label
            workspace.mkdir()
            (workspace / "lakefile.lean").write_text(lakefile, encoding="utf-8")
            observed = directory / f"{label}.json"
            subprocess.run(
                command(workspace),
                env=dict(environment, BEAM_TEST_OBSERVED_ENV=str(observed)),
                cwd=workspace,
                stdout=subprocess.DEVNULL,
                check=True,
                timeout=60,
            )
            return json.loads(observed.read_text(encoding="utf-8"))

        clean = {key: value for key, value in os.environ.items() if key not in variables}
        baseline = observe(
            "baseline", lambda _: [sdk / "bin" / ("lake" + suffix), "script", "run", "beamSharedRuntimeFiles"], clean
        )
        polluted = dict(os.environ, **{key: sentinel for key in variables})
        through_beam = observe(
            "construction", lambda workspace: [fixture, "lake-environment", sdk, workspace], polluted
        )
        leaked = sorted(key for key, value in through_beam.items() if value == sentinel)
        assert not leaked, f"construction passed inherited values to Lake: {leaked}"
        assert through_beam == baseline, (
            f"construction changed Lake's environment: {through_beam} != SDK baseline {baseline}"
        )
        for key in variables:
            if baseline[key] is not None:
                host_skip(
                    f"construction-lake-environment-{key}",
                    f"the SDK sets {key} before observation, which can mask an inherited value",
                )
    print("standalone construction matches the clean SDK baseline", flush=True)


def write_command(path, body):
    path.write_text("#!/bin/sh\nset -eu\n" + body, encoding="utf-8")
    path.chmod(0o755)


def sdk_stand_ins(directory):
    """Provide one selected SDK and report any attempted ambient fallback."""
    sdk = directory / "SDK with spaces"
    (sdk / "bin").mkdir(parents=True)
    (sdk / "lib/lean").mkdir(parents=True)
    alias = directory / "SDK alias"
    alias.symlink_to(sdk, target_is_directory=True)
    commands = directory / "commands"
    commands.mkdir()
    trace = directory / "trace"
    trace.mkdir()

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
        sdk / "bin/lean",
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
        sdk / "bin/lake",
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
    env = dict(
        os.environ,
        PATH=str(commands) + os.pathsep + os.environ["PATH"],
        LEAN=str(commands / "lean"),
        LEAN_SYSROOT=str(directory / "poison-sysroot"),
        SDK_REAL=str(sdk),
        SDK_PREFIX=str(alias),
        SDK_TRACE=str(trace),
        SDK_PREFIX_STATUS="0",
        SDK_VERSION="Lean (version 4.34.1, fixture platform)",
        SDK_VERSION_STATUS="0",
        SDK_BUILD_STATUS="0",
    )
    for key in ["LAKE_HOME", "LEAN_PATH", "LEAN_SRC_PATH", "LEAN_CC", "LEAN_AR", "LEAN_ABORT_ON_PANIC"]:
        env[key] = "unrelated-ambient-override"
    return sdk, trace, env


def trace_lines(trace, name):
    return (trace / name).read_text(encoding="utf-8").splitlines()


def check_installer_environment(directory):
    """The installer resolves the pinned frontend and runs exactly its Lake."""
    command = [
        "bash",
        "-c",
        """
source scripts/install-beam.sh
dont_ask=1
prepared_repo_toolchain=leanprover/lean4:v4.34.1
runtime_artifacts_ready() { test -f "$SDK_TRACE/lake"; }
ensure_runtime_artifacts
""",
    ]
    no_sdk = "elan selected no SDK directory for leanprover/lean4:v4.34.1"
    for label, overrides, status, diagnostic, reaches_lake in [
        ("selected", {}, 0, None, True),
        ("missing prefix", {"SDK_PREFIX": str(directory / "missing")}, 1, no_sdk, False),
        ("empty prefix", {"SDK_PREFIX": ""}, 1, no_sdk, False),
        ("selected SDK without Lake", {}, 1, "SDK at {sdk} has no executable bin/lake", False),
        ("failed prefix with valid stdout", {"SDK_PREFIX_STATUS": "7"}, 7, "fixture selected prefix failed", False),
        ("failed selected Lake", {"SDK_BUILD_STATUS": "9"}, 9, None, True),
    ]:
        root = directory / label
        sdk, trace, env = sdk_stand_ins(root)
        if label == "selected SDK without Lake":
            (sdk / "bin/lake").unlink()
        result = subprocess.run(command, cwd=ROOT, env=env | overrides, capture_output=True, check=False, timeout=15)
        assert not (trace / "ambient").exists(), (label, "installer invoked ambient lean or lake")
        assert result.returncode == status, (label, result)
        if diagnostic is not None:
            assert os.fsencode(diagnostic.format(sdk=sdk)) in result.stderr, (label, result)
        assert trace_lines(trace, "elan") == ["run", "--install", "leanprover/lean4:v4.34.1", "lean", "--print-prefix"]
        assert trace_lines(trace, "elan-sysroot") == ["<unset>"], label
        assert (trace / "lake").is_file() is reaches_lake, (label, result)
        if reaches_lake:
            assert trace_lines(trace, "lake") == [
                "build",
                "Beam.LSP:shared",
                "beam-cli",
                "beam-daemon",
                "lean-beam-mcp",
                "beam-install-runtime",
            ]
            assert trace_lines(trace, "lake-compiler") == [str(sdk / "bin/lean"), str(sdk)], label
    print("installer frontend uses the pinned SDK without ambient fallback", flush=True)


def check_target_sdk(directory):
    """Target fingerprinting and shared-runtime listing use the same selected SDK."""
    selector = "leanprover/lean4:v4.34.1"
    for label, overrides, error in [
        ("selected", {}, None),
        ("empty prefix", {"SDK_PREFIX": ""}, "returned empty stdout"),
        ("failed prefix with valid stdout", {"SDK_PREFIX_STATUS": "7"}, "fixture selected prefix failed"),
        ("missing selected compiler", {}, "could not execute external process"),
        ("empty selected version", {"SDK_VERSION": ""}, "selected compiler command failed"),
        ("failed version with valid stdout", {"SDK_VERSION_STATUS": "9"}, "fixture selected version failed"),
        ("wrong selected version", {"SDK_VERSION": "Lean (version 4.35.0, fixture platform)"}, "name/version mismatch"),
    ]:
        root = directory / label
        sdk, trace, env = sdk_stand_ins(root)
        if label == "missing selected compiler":
            (sdk / "bin/lean").unlink()
        result = subprocess.run(
            [fixture, "target-sdk", selector, root],
            cwd=ROOT,
            env=env | overrides,
            capture_output=True,
            check=False,
            timeout=15,
        )
        assert trace_lines(trace, "elan") == ["run", selector, "lean", "--print-prefix"], label
        assert trace_lines(trace, "elan-sysroot") == ["<unset>"], label
        assert not (trace / "ambient").exists(), (label, "target invoked ambient lean or lake")
        if error is not None:
            assert result.returncode != 0 and error.encode("utf-8") in result.stderr, (label, result)
            if label == "missing selected compiler":
                assert os.fsencode(sdk / "bin/lean") in result.stderr, result
            assert result.stdout == b"", (label, result)
            assert not (trace / "lake").exists(), (label, "rejected SDK reached runtime listing")
            continue
        assert result.returncode == 0, result
        assert decode_json(result.stdout) == {
            "fingerprint": {
                "leanVersion": "Lean (version 4.34.1, fixture platform)",
                "leanPrefix": str(sdk),
                "leanLibDir": str(sdk / "lib/lean"),
                "lakeVersion": "fixture Lake 8.0",
                "compilerRevision": "c0123456789abcdef0123456789abcdef0123456",
            },
            "paths": ["lib/lean/libfixture.so"],
        }, result
        assert trace_lines(trace, "lean") == ["--version", "--print-libdir", "--githash"]
        assert trace_lines(trace, "lean-sysroot") == ["<unset>"] * 3
        assert trace_lines(trace, "lake-version-sysroot") == ["<unset>"]
        assert trace_lines(trace, "lake") == ["script", "run", "beamSharedRuntimeFiles"]
        assert trace_lines(trace, "lake-compiler") == [str(sdk / "bin/lean"), str(sdk)]
    print("standalone construction fingerprints and invokes the selected target SDK", flush=True)


def main():
    check_hardlinked_output()
    check_lake_environment(sdk_for_lake_environment(os.environ))
    if os.name == "posix":
        with tempfile.TemporaryDirectory(prefix="beam-sdk-selection-") as temporary:
            directory = Path(temporary).resolve()
            check_installer_environment(directory / "frontend")
            check_target_sdk(directory / "target")

    if os.name == "nt":
        # Native Windows paths already contain backslashes. Use the real installed hash tool.
        check("beam construction-", os.environ.copy())
    else:
        tools = [(name, shutil.which(name)) for name in ["sha256sum", "shasum"]]
        assert any(path for _, path in tools), "construction fixture needs a real checksum tool"
        for name, executable in tools:
            if executable is None:
                continue
            with tempfile.TemporaryDirectory(prefix="beam-checksum-tool-") as temporary:
                tool = Path(temporary) / name
                tool.symlink_to(executable)
                environment = dict(os.environ, PATH=temporary)
                for prefix in ["beam construction-", "beam construction-back\\slash-", "beam construction-new\nline-"]:
                    check(prefix, environment)
                print(f"construction raw-byte hashes and escaped filenames: {name} passed", flush=True)

        valid = "a" * 64
        for label, token, exit_code in [
            ("empty", "", 0),
            ("short", "abc", 0),
            ("bad-hex", "g" * 64, 0),
            ("double-marker", "\\\\" + valid, 0),
            ("nonzero", valid, 7),
        ]:
            with tempfile.TemporaryDirectory(prefix="beam-checksum-reject-") as temporary:
                directory = Path(temporary)
                tool = directory / "sha256sum"
                tool.write_text(
                    '#!/bin/sh\nif [ "${1-}" = --version ]; then exit 0; fi\n'
                    + "printf '%s\\n' "
                    + shlex.quote(token + "  -")
                    + f"\nexit {exit_code}\n",
                    encoding="utf-8",
                )
                tool.chmod(0o755)
                result = subprocess.run(
                    [fixture, directory / "construction"],
                    env=dict(os.environ, PATH=temporary),
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    timeout=90,
                )
                message = "SHA-256 command failed" if exit_code else "invalid SHA-256 digest"
                assert result.returncode != 0 and message in result.stderr, (label, result)
                assert not (directory / "construction/one-target/manifest.json").exists(), label
        print("construction malformed checksums and failed hash commands rejected", flush=True)


if __name__ == "__main__":
    with legacy_python_environment("execution"):
        main()
