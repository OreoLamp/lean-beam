# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""A nonstandard SDK layout relocates one Lake file; a launcher script is refused before building.

Both are process contracts of the production per-target path (`buildTarget`, staging and
qualification), run through `beam-installation-construction-fixture nonstandard-target`. Discarding
the resulting build without following its toolchain links, and copying outputs exactly into
staging, are owned by the Lean `installation.construction.{discard-keeps-linked-toolchain,stage-output}`
cases.
"""

import os
import shlex
import shutil
import subprocess
from pathlib import Path

import pytest
from beam_test.host_skips import host_skip
from beam_test.json_wire import decode_json
from beam_test.test_env import apply_overrides, prepare_construction_environment

pytestmark = [
    pytest.mark.component,
    pytest.mark.skipif(os.name != "posix", reason="nonstandard SDK layouts are supported only on POSIX"),
]

LAKE_VARIABLES = ["LAKE_HOME", "LEAN_PATH", "LEAN_SRC_PATH", "LEAN_CC", "LEAN_AR", "LEAN_ABORT_ON_PANIC"]

LAKEFILE = """import Lake
open Lake DSL
package beam
lean_lib Beam.LSP
lean_exe "beam-daemon" where
  root := `Beam.FixtureDaemon

script beamSharedRuntimeFiles do
  let lean ← getLeanInstall
  let lake ← getLakeInstall
  unless (← IO.getEnv "LEAN") == some lean.lean.toString do
    throw <| IO.userError "construction changed its selected compiler"
  unless (← IO.getEnv "LAKE_HOME") == some lake.home.toString do
    throw <| IO.userError "construction did not use its private Lake home"
  for key in ["LEAN_SYSROOT", "LEAN_PATH", "LEAN_SRC_PATH", "LEAN_CC", "LEAN_AR", "LEAN_ABORT_ON_PANIC"] do
    if (← IO.getEnv key).isSome then throw <| IO.userError s!"inherited {key}"
  let library := lake.libDir / "Lake.olean"
  unless ← library.pathExists do throw <| IO.userError "missing adapted Lake module"
  -- Stage real SDK bytes, as the normal Beam build does, before recording the inventory.
  let shared := (LakeInstall.ofLean lean).sharedDynlib
  let libraries := shared.deps.push shared
  let destination := System.FilePath.mk ".lake/build/lib/lean"
  IO.FS.createDirAll destination
  for lib in libraries do
    IO.FS.writeBinFile (destination / lib.path.fileName.get!) (← IO.FS.readBinFile lib.path)
  IO.println (Lean.toJson (libraries.map fun lib => "lib/lean/" ++ lib.path.fileName.get!)).compress
  return 0
"""

PLUGIN_SOURCE = """import Lean
initialize
  if let some marker ← IO.getEnv "BEAM_TEST_PLUGIN_OBSERVED" then
    IO.FS.writeFile marker Lean.githash
"""


@pytest.fixture
def fixture_binary(checkout_binary):
    return checkout_binary("beam-installation-construction-fixture")


@pytest.fixture
def construction_env(tmp_path):
    return prepare_construction_environment(tmp_path / "construction-env")


def run(arguments, *, cwd, env, timeout=120):
    return subprocess.run(arguments, cwd=cwd, env=env, text=True, capture_output=True, timeout=timeout)


def prepare_sdk(root, original):
    """Keep Lake modules only in a distinct directory; retain the real compiler and Lake."""
    sdk = root / "SDK with spaces"
    modules = root / "stage1 modules"
    sdk.mkdir()
    modules.mkdir()
    for entry in original.iterdir():
        if entry.name not in {"bin", "lib"}:
            (sdk / entry.name).symlink_to(entry, target_is_directory=entry.is_dir())
    (sdk / "lib").mkdir()
    for entry in (original / "lib").iterdir():
        if entry.name != "lean":
            (sdk / "lib" / entry.name).symlink_to(entry, target_is_directory=entry.is_dir())
    (sdk / "lib/lean").mkdir()
    for entry in (original / "lib/lean").iterdir():
        (modules / entry.name).symlink_to(entry, target_is_directory=entry.is_dir())
        if entry.name != "Lake" and not entry.name.startswith("Lake."):
            (sdk / "lib/lean" / entry.name).symlink_to(entry, target_is_directory=entry.is_dir())
    (sdk / "bin").mkdir()
    for entry in (original / "bin").iterdir():
        if entry.name not in {"lean", "lake"}:
            (sdk / "bin" / entry.name).symlink_to(entry, target_is_directory=entry.is_dir())
    # Copy Lake so it observes this SDK's layout instead of its original executable directory.
    shutil.copy2(original / "bin/lake", sdk / "bin/lake")
    (sdk / "bin/lean").write_text(
        "#!/bin/sh\n"
        'if [ -n "${BEAM_TEST_LEAN_LOG-}" ]; then\n'
        '  printf \'%s\\n\' "$@" >> "$BEAM_TEST_LEAN_LOG"\nfi\n'
        'case "${1-}" in\n'
        f"  --print-prefix) printf '%s\\n' {shlex.quote(str(sdk))} ;;\n"
        f"  --print-libdir) printf '%s\\n' {shlex.quote(str(modules))} ;;\n"
        f"  *) export LEAN_SYSROOT={shlex.quote(str(sdk))}; "
        f'exec {shlex.quote(str(original / "bin/lean"))} "$@" ;;\n'
        "esac\n",
        encoding="utf-8",
    )
    (sdk / "bin/lean").chmod(0o755)
    return sdk, modules


def is_launcher_script(path):
    with open(path, "rb") as handle:
        return handle.read(2) == b"#!"


def test_launcher_script_lake_is_refused_before_building(tmp_path, repo_sdk, fixture_binary, construction_env):
    """The adapter relocates one Lake file, so a launcher script must be refused before any build."""
    sdk, _ = prepare_sdk(tmp_path, repo_sdk)
    (sdk / "bin/lake").unlink()
    # A working launcher, so SDK fingerprinting succeeds and only the adapter can refuse it.
    (sdk / "bin/lake").write_text(f'#!/bin/sh\nexec {shlex.quote(str(repo_sdk / "bin/lake"))} "$@"\n', encoding="utf-8")
    (sdk / "bin/lake").chmod(0o755)
    source = tmp_path / "launcher source"
    source.mkdir()
    (source / "lakefile.lean").write_text("import Lake\nopen Lake DSL\npackage beam\n", encoding="utf-8")
    build = tmp_path / "build"

    rejected = run(
        [fixture_binary, "nonstandard-target", sdk, source, build, tmp_path / "staged"],
        cwd=tmp_path,
        env=construction_env,
    )

    assert rejected.returncode != 0, rejected.stdout + rejected.stderr
    assert "to be the Lake executable, not a launcher script" in rejected.stderr, rejected.stderr
    assert not (build / "lake-home").exists(), "rejected launcher still produced a private Lake home"


def test_nonstandard_layout_builds_and_stages_a_target_through_one_relocated_lake_file(
    tmp_path, repo_sdk, fixture_binary, construction_env, capsys
):
    if is_launcher_script(repo_sdk / "bin/lake"):
        # The adaptation premise is a relocatable Lake executable; this SDK cannot supply one.
        reason = (
            f"host SDK {repo_sdk / 'bin/lake'} is a launcher script (for example a Nix-patched "
            "toolchain), so it cannot model a nonstandard development SDK"
        )
        with capsys.disabled():
            host_skip("nonstandard-sdk-adapter", reason)
        pytest.skip(reason)
    sdk, modules = prepare_sdk(tmp_path, repo_sdk)
    assert modules.resolve() != (sdk / "lib/lean").resolve()
    assert not (sdk / "lib/lean/Lake.olean").exists()
    source = tmp_path / "target source"
    (source / "Beam").mkdir(parents=True)
    (source / "lakefile.lean").write_text(LAKEFILE, encoding="utf-8")
    (source / "Beam/FixtureDaemon.lean").write_text('def main : IO Unit := IO.println "nonstandard fixture"\n')
    (source / "Beam/LSP.lean").write_text(PLUGIN_SOURCE, encoding="utf-8")
    # This SDK cannot accidentally pass through the standard-layout construction path.
    direct = run([sdk / "bin/lake", "script", "run", "beamSharedRuntimeFiles"], cwd=source, env=construction_env)
    assert direct.returncode != 0, "fixture did not require nonstandard layout adaptation"

    marker = tmp_path / "plugin-observed"
    invocation_log = tmp_path / "lean-invocations"
    build, staging = tmp_path / "build", tmp_path / "staged target"
    polluted = apply_overrides(
        dict(construction_env),
        {
            "BEAM_TEST_PLUGIN_OBSERVED": marker,
            "BEAM_TEST_LEAN_LOG": invocation_log,
            **dict.fromkeys(LAKE_VARIABLES, "unrelated-build-override"),
        },
    )
    built = run([fixture_binary, "nonstandard-target", sdk, source, build, staging], cwd=tmp_path, env=polluted)

    assert built.returncode == 0, built.stdout + built.stderr
    fingerprint = decode_json(built.stdout.encode())
    assert Path(fingerprint["leanPrefix"]) == sdk
    assert Path(fingerprint["leanLibDir"]) == modules
    # One Lake file is relocated: the private home holds this SDK's Lake executable and links the
    # Lake modules back to the directory that really contains them.
    home = build / "lake-home"
    assert (home / ".lake/build/bin/lake").read_bytes() == (sdk / "bin/lake").read_bytes()
    assert (home / ".lake/build/lib/lean/Lake.olean").is_symlink()
    assert (home / ".lake/build/lib/lean/Lake.olean").resolve() == (modules / "Lake.olean").resolve()
    # Qualification loaded the staged plugin, under the compiler that was fingerprinted.
    assert marker.read_text() == fingerprint["compilerRevision"]
    arguments = invocation_log.read_text().splitlines()
    plugins = [arg.removeprefix("--plugin=") for arg in arguments if arg.startswith("--plugin=")]
    assert plugins and all(Path(plugin).parent == staging.resolve() for plugin in plugins), (
        f"qualification did not load the staged plugin: {plugins}"
    )
    assert any(arg.endswith("/qualification/Probe.lean") for arg in arguments), arguments
