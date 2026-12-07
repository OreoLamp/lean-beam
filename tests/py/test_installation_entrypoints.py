# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Shipped entry points cannot select foreign components or attach across installations.

Every case runs the shipped frontends and daemon of a staged installation with a hostile ambient
environment: `BEAM_HOME` and `PATH` name a foreign installation whose every executable records an
invocation and fails. The installation `G with spaces` is staged once per module, together with an
independent byte-identical copy `H` nested beneath it; cases that mutate either restore it before
the next case, and per-case state (projects, sessions, the foreign installation and its marker) is
owned by the case.

Not owned here: installed launcher identity, provenance and ambient-Elan immunity (integration),
MCP protocol and dispatch (Lean `mcp.*` cases), and the staged layout's construction rules.
"""

import json
import os
import shlex
import shutil
import subprocess
import sys
import time
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path

import pytest
from beam_test.host_skips import host_skip
from beam_test.installation_fixture import EXE, stage
from beam_test.json_wire import decode_json
from beam_test.mcp_scenarios import call_tool, expect_error_code, initialize, launch_mcp_client
from beam_test.test_env import apply_overrides

pytestmark = pytest.mark.component

# The only search path Beam links into its executables (lakefile.lean beamSharedRuntimeLinkArgs).
BEAM_ELF_RUNPATH = "$ORIGIN/../lib/lean"
UNAVAILABLE_REMEDY = "restore or link its exact Lean installation, then retry"


def elf_search_path(readelf, executable):
    """Return an ELF executable's RUNPATH/RPATH entries."""
    result = subprocess.run([readelf, "-d", executable], text=True, capture_output=True, timeout=15)
    assert result.returncode == 0, result.stderr
    entries = []
    for line in result.stdout.splitlines():
        if "(RUNPATH)" in line or "(RPATH)" in line:
            entries += line.partition("[")[2].rstrip().removesuffix("]").split(":")
    return entries


def host_search_path_shadowing(readelf, executable, library):
    """Name search-path entries a host compiler wrapper added that also provide `library`.

    Some host compilers (for example the Nix cc-wrapper) add an rpath for every -L directory at link
    time. Beam cannot portably remove those entries, but its own entry must still come first.
    """
    entries = elf_search_path(readelf, executable)
    if entries == [BEAM_ELF_RUNPATH]:
        return []
    assert entries and entries[0] == BEAM_ELF_RUNPATH, f"{executable} does not search its own runtime first: {entries}"
    origin = str(executable.resolve().parent)
    return [entry for entry in entries[1:] if (Path(entry.replace("$ORIGIN", origin)) / library.name).exists()]


def run(command, *arguments, env, cwd, input=None):
    return subprocess.run(
        [command, *arguments], env=env, cwd=cwd, input=input, text=True, capture_output=True, timeout=30
    )


def invocations(marker):
    return marker.read_bytes() if marker.exists() else b""


def write_project(root, selector, name, *, library=False):
    root.mkdir()
    (root / "lean-toolchain").write_text(f"{selector}\n")
    (root / "lakefile.toml").write_text(f'name = "{name}"\n' + ('[[lean_lib]]\nname = "Smoke"\n' if library else ""))
    (root / "Smoke.lean").write_text("def smoke : Nat := 42\n")
    return root


@dataclass(frozen=True)
class Installations:
    g: Path
    h: Path
    record: dict
    target: dict
    compiler: Path
    unrelated_sdk: Path
    unrelated_lean: Path
    unrelated_marker: Path
    reselected: bool

    @property
    def cli(self):
        return self.g / self.record["components"]["frontends"]["cli"]

    @property
    def mcp(self):
        return self.g / self.record["components"]["frontends"]["mcp"]

    @property
    def daemon(self):
        return self.g / self.target["daemon"]

    @property
    def h_cli(self):
        return self.h / self.record["components"]["frontends"]["cli"]


@pytest.fixture(scope="module")
def installations(pytestconfig, tmp_path_factory, repo_sdk):
    """Stage `G with spaces`, then relocate an independent identical copy beneath its root."""
    directory = tmp_path_factory.mktemp("entrypoints").resolve()
    marker = directory / "construction-invocations"
    shim = directory / "construction-shim"
    shim.mkdir()
    fake_elan = shim / "elan"
    fake_elan.write_text(f'#!/bin/sh\nprintf invoked >> "{marker}"\nexit 99\n')
    fake_elan.chmod(0o755)
    unrelated_sdk = directory / "unrelated-sdk"
    unrelated_lean = unrelated_sdk / "bin" / ("lean" + EXE)
    unrelated_lean.parent.mkdir(parents=True)
    unrelated_lean.write_bytes(fake_elan.read_bytes())
    unrelated_lean.chmod(0o755)
    g = directory / "G with spaces"
    selector = (pytestconfig.rootpath / "lean-toolchain").read_text(encoding="utf-8").strip()
    # The fixture captures its compiler first; constructing with it must not reselect via elan.
    compiler = stage(
        g,
        repo=pytestconfig.rootpath,
        admitted=(selector, repo_sdk),
        extra_target=unrelated_lean,
        constructor_overrides={"PATH": str(shim) + os.pathsep + os.environ["PATH"]},
    )
    reselected = marker.exists()
    sibling = directory / "H"
    shutil.copytree(g, sibling)
    h = g / "independent-H"
    sibling.rename(h)
    record = decode_json((g / "manifest.json").read_bytes())
    assert decode_json((h / "manifest.json").read_bytes()) == record
    target, _ = record["components"]["targets"]
    return Installations(g, h, record, target, compiler, unrelated_sdk, unrelated_lean, marker, reselected)


@dataclass(frozen=True)
class Foreign:
    root: Path
    marker: Path


@pytest.fixture
def foreign(tmp_path):
    """A foreign installation whose every executable records an invocation and fails."""
    marker = tmp_path / "foreign-invocations"
    root = tmp_path / "foreign"
    (root / "bin").mkdir(parents=True)
    for name in ["lean", "lake", "elan", "beam-cli", "beam-daemon", "lean-beam-mcp"]:
        path = root / "bin" / (name + EXE)
        path.write_text(f'#!/bin/sh\nprintf invoked >> "{marker}"\nexit 99\n')
        path.chmod(0o755)
    yield Foreign(root, marker)
    if marker.exists():
        pytest.fail(f"a foreign component was invoked: {marker.read_bytes()!r}", pytrace=False)


@pytest.fixture
def runtime_overrides(tmp_path, execution_env, foreign):
    """Ambient state that points at the foreign installation and a case-owned session root."""
    return {
        "BEAM_HOME": foreign.root,
        "BEAM_SESSION_ROOT": tmp_path / "sessions",
        "PATH": str(foreign.root / "bin") + os.pathsep + execution_env["PATH"],
    }


@pytest.fixture
def env(execution_env, runtime_overrides):
    return apply_overrides(dict(execution_env), runtime_overrides)


@pytest.fixture
def admission_env(tmp_path, env):
    """Like `env`, with a home and Elan home that must never be created."""
    result = dict(env, HOME=str(tmp_path / "admission-home"), ELAN_HOME=str(tmp_path / "admission-elan"))
    result.pop("BEAM_SESSION_ROOT")
    return result


@pytest.fixture
def project(tmp_path, installations):
    return write_project(tmp_path / "project", installations.compiler, "entrypoint_smoke", library=True)


@pytest.fixture(params=["missing", "dangling"])
def unavailable_sdk(request, installations):
    """Make the unrelated SDK recorded as G's second target unavailable, then restore it."""
    sdk, lean = installations.unrelated_sdk, installations.unrelated_lean
    contents = lean.read_bytes()
    parked = sdk.with_name(sdk.name + "-parked")
    if request.param == "missing":
        lean.unlink()
    else:
        sdk.rename(parked)
        sdk.symlink_to(sdk.parent / "absent-sdk", target_is_directory=True)
    try:
        yield sdk
    finally:
        if request.param == "missing":
            lean.write_bytes(contents)
            lean.chmod(0o755)
        else:
            sdk.unlink()
            parked.rename(sdk)


@pytest.fixture
def unavailable_project(tmp_path, unavailable_sdk):
    return write_project(tmp_path / "unavailable-project", unavailable_sdk, "unavailable_target")


@pytest.fixture
def restore_after(tmp_path):
    """Back up files before a case mutates them and put them back, mode included."""
    saved = []

    def keep(*paths):
        for path in paths:
            backup = tmp_path / "backup" / str(len(saved))
            backup.parent.mkdir(exist_ok=True)
            shutil.copy2(path, backup)
            saved.append((path, backup))

    yield keep
    for path, backup in saved:
        path.unlink(missing_ok=True)
        shutil.copy2(backup, path)


@contextmanager
def serving(cli, project, env, log_path):
    """Run `serve` as the session owner until its readiness receipt, and stop it on exit."""
    with log_path.open("w") as log:
        owner = subprocess.Popen(
            [cli, "--root", project, "serve"],
            cwd=project,
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=log,
            start_new_session=True,
        )
    try:
        deadline = time.monotonic() + 30
        while "serving Beam session" not in log_path.read_text():
            assert owner.poll() is None, log_path.read_text()
            assert time.monotonic() < deadline, log_path.read_text()
            time.sleep(0.05)
        yield owner
    finally:
        try:
            if owner.poll() is None:
                run(cli, "--root", project, "stop", env=env, cwd=project)
                owner.wait(timeout=30)
        finally:
            if owner.poll() is None:
                owner.kill()
                owner.wait()


def test_construction_with_a_captured_compiler_does_not_reselect_through_elan(installations):
    assert not installations.reselected, "construction reselected the captured frontend SDK"


def test_unavailable_target_leaves_cli_identity_and_other_targets_intact(
    installations, env, tmp_path, project, unavailable_project
):
    g = installations.g
    manifest = (g / "manifest.json").read_bytes()
    unrelated_before = invocations(installations.unrelated_marker)
    for executable in [installations.cli, installations.mcp, g / "bin/lean-beam", g / "bin/lean-beam-mcp"]:
        for cwd in [project, unavailable_project]:
            version = run(executable, "--version", env=env, cwd=cwd)
            assert version.returncode == 0 and str(g) in version.stdout, (executable, cwd, version)
    healthy = run(installations.cli, "doctor", "--json", env=env, cwd=project)
    assert healthy.returncode == 0 and "error" not in decode_json(healthy.stdout.encode()), healthy
    rejected = run(installations.cli, "doctor", "--json", env=env, cwd=unavailable_project)
    assert rejected.returncode == 1, rejected
    failure = decode_json(rejected.stdout.encode())["error"]
    assert failure["code"] == "setupError", failure
    assert "unavailable locally" in failure["message"], failure
    assert UNAVAILABLE_REMEDY in failure["message"], failure
    assert "reinstall" not in failure["message"], failure
    assert not rejected.stderr, rejected.stderr
    assert (g / "manifest.json").read_bytes() == manifest
    assert not (unavailable_project / ".beam").exists()
    assert invocations(installations.unrelated_marker) == unrelated_before, "unavailable target ran a compiler"


def test_unavailable_target_is_denied_per_request_over_mcp_while_a_healthy_runtime_serves(
    installations, runtime_overrides, tmp_path, project, unavailable_project
):
    g = installations.g
    manifest = (g / "manifest.json").read_bytes()
    unrelated_before = invocations(installations.unrelated_marker)
    client = launch_mcp_client(
        [installations.mcp], cwd=tmp_path, timeout=30, label="unavailable target", extra_env=runtime_overrides
    )
    with client:
        initialize(client)
        identity = call_tool(client, "beam_version")
        assert identity.field("beam_home") == str(g), identity
        assert identity.flag("runtime_active") is False, identity
        denied = expect_error_code(
            client.request(
                "tools/call",
                {
                    "name": "lean_sync",
                    "arguments": {"workspace": {"root": str(unavailable_project)}, "path": "Smoke.lean"},
                },
            ),
            -32600,
        )
        assert "unavailable locally" in denied["message"], denied
        assert UNAVAILABLE_REMEDY in denied["message"], denied
        assert "reinstall" not in denied["message"], denied
        synced = call_tool(client, "lean_sync", {"workspace": {"root": str(project)}, "path": "Smoke.lean"})
        assert synced.version is not None and "save_ready" in synced.fields, synced
        client.finish()
    assert (g / "manifest.json").read_bytes() == manifest
    assert not (unavailable_project / ".beam").exists()
    assert invocations(installations.unrelated_marker) == unrelated_before, "unavailable target ran a compiler"


@pytest.mark.parametrize("existing", [False, True], ids=["fresh-state", "existing-state"])
@pytest.mark.parametrize("explicit", [False, True], ids=["project-session", "explicit-session-dir"])
def test_serve_for_a_target_outside_the_installation_is_refused_before_session_state(
    installations, admission_env, tmp_path, foreign, explicit, existing
):
    project = write_project(tmp_path / "rejected-project", foreign.root, "rejected_target")
    control = tmp_path / "rejected-session" if explicit else project / ".beam"
    if existing:
        control.mkdir(mode=0o700)
        (control / "retained-owner-state").write_bytes(b"must not change\n")
        control_mode = control.stat().st_mode
    arguments = ["--root", str(project)]
    if explicit:
        arguments += ["--session-dir", str(control)]
    refused = run(installations.cli, *arguments, "serve", env=admission_env, cwd=project)
    assert refused.returncode == 1, refused
    assert "has no runtime for" in refused.stderr, refused.stderr
    error = decode_json(refused.stdout.encode())["error"]
    assert error["code"] == "setupError", error
    assert error["data"]["selector_path"] == str(project / "lean-toolchain"), error
    assert error["data"]["selector_text"] == str(foreign.root), error
    assert "remedy_command" not in error["data"], error
    if existing:
        assert [path.name for path in control.iterdir()] == ["retained-owner-state"]
        assert (control / "retained-owner-state").read_bytes() == b"must not change\n"
        assert control.stat().st_mode == control_mode
    else:
        assert not control.exists(), f"rejected target created session state: {control}"
    if explicit:
        assert not (project / ".beam").exists()
    assert not Path(admission_env["HOME"]).exists()
    assert not Path(admission_env["ELAN_HOME"]).exists()


@pytest.fixture
def source_checkout(tmp_path, foreign):
    """A Lean source checkout selecting its stage1 SDK directly, without a lakefile."""
    root = tmp_path / "lean4 source"
    compiler = root / "build/release/stage1/bin" / ("lean" + EXE)
    compiler.parent.mkdir(parents=True)
    compiler.write_bytes((foreign.root / "bin" / ("lean" + EXE)).read_bytes())
    compiler.chmod(0o755)
    (root / "lean-toolchain").write_text("build/release/stage1\n")
    return root, compiler


@pytest.mark.parametrize("selection", ["working-directory", "root-option"])
def test_source_checkout_compiler_without_a_beam_runtime_is_diagnosed_not_run(
    installations, admission_env, tmp_path, source_checkout, selection
):
    root, compiler = source_checkout
    selector = root / "lean-toolchain"
    selector_bytes = selector.read_bytes()
    arguments, cwd = ((), root) if selection == "working-directory" else (("--root", str(root)), tmp_path)
    diagnosis = run(installations.cli, *arguments, "doctor", "--json", env=admission_env, cwd=cwd)
    assert diagnosis.returncode == 1, diagnosis
    error = decode_json(diagnosis.stdout.encode())["error"]
    assert error["code"] == "setupError", error
    assert str(compiler.resolve()) in error["message"], error
    assert "has no runtime for" in error["message"], error
    assert "compiler was found" in error["message"], error
    assert "docs/CUSTOM_TOOLCHAINS.md" in error["message"], error
    assert f"project root: {root}" in error["data"]["diagnostics"], error
    assert "daemon status: absent" in error["data"]["diagnostics"], error
    assert not diagnosis.stderr, diagnosis.stderr
    assert not (root / ".beam").exists(), "doctor created session state"
    assert selector.read_bytes() == selector_bytes, "doctor changed project selection"
    assert not Path(admission_env["HOME"]).exists()
    assert not Path(admission_env["ELAN_HOME"]).exists()


def test_source_checkout_without_a_compiler_is_unavailable_not_runtimeless(
    installations, admission_env, source_checkout
):
    root, compiler = source_checkout
    compiler.unlink()
    diagnosis = run(installations.cli, "doctor", env=admission_env, cwd=root)
    assert diagnosis.returncode == 1, diagnosis
    assert "unavailable locally" in diagnosis.stderr, diagnosis.stderr
    assert "has no runtime for" not in diagnosis.stderr, diagnosis.stderr
    assert not (root / ".beam").exists()
    assert not Path(admission_env["HOME"]).exists()
    assert not Path(admission_env["ELAN_HOME"]).exists()


@pytest.mark.parametrize("entry", ["cli", "mcp", "daemon"])
def test_each_executable_carries_its_own_shared_library_closure(
    installations, env, tmp_path, capsys, require_host_tool, entry
):
    core = "libleanshared" + (".dylib" if sys.platform == "darwin" else ".so")
    executable, arguments, library_root = {
        "cli": (installations.cli, ["--version"], installations.g),
        "mcp": (installations.mcp, ["--version"], installations.g),
        "daemon": (installations.daemon, ["build-info"], installations.daemon.parent.parent),
    }[entry]
    library = library_root / "lib/lean" / core
    assert library.is_file(), f"missing constructed runtime library: {library}"
    intact = run(executable, *arguments, env=env, cwd=tmp_path)
    assert intact.returncode == 0, intact
    if sys.platform.startswith("linux"):
        require_host_tool("readelf", "elf-runtime-closure")
        shadowing = host_search_path_shadowing(shutil.which("readelf"), executable, library)
        if shadowing:
            reason = (
                f"the host linker added RUNPATH entries that also provide {core}: "
                f"{', '.join(shadowing)}; Beam's own entry is first, so an intact installation "
                "still loads its own copy, but removing that copy cannot fail here"
            )
            with capsys.disabled():
                host_skip(f"shared-library-closure:{executable.name}", reason)
            pytest.skip(reason)
    parked = library.with_name(library.name + ".parked")
    library.rename(parked)
    try:
        removed = run(executable, *arguments, env=env, cwd=tmp_path)
    finally:
        parked.rename(library)
    assert removed.returncode != 0, removed


@pytest.fixture
def ambient_elan(tmp_path, env):
    """Ambient state that would redirect Elan: a shimmed `elan which lean` and an `ELAN_TOOLCHAIN` override.

    Returns (overridden environment, baseline environment, marker); the marker exists only if the
    foreign `lean` the shim names was executed.
    """
    real_elan = shutil.which("elan")
    marker = tmp_path / "foreign-lean-executed"
    shim = tmp_path / "elan-shim"
    shim.mkdir()
    foreign_lean = shim / "foreign-lean"
    foreign_lean.write_text(f'#!/bin/sh\nprintf executed >> "{marker}"\nexit 99\n')
    foreign_lean.chmod(0o755)
    elan = shim / "elan"
    fallback = f'exec "{real_elan}" "$@"' if real_elan else "exit 98"
    elan.write_text(
        f'#!/bin/sh\nif [ "$1" = which ] && [ "$2" = lean ]; then printf \'%s\\n\' "{foreign_lean}"; exit 0; fi\n'
        f"{fallback}\n"
    )
    elan.chmod(0o755)
    baseline = {key: value for key, value in env.items() if key != "ELAN_TOOLCHAIN"}
    overridden = dict(baseline, PATH=str(shim) + os.pathsep + env["PATH"], ELAN_TOOLCHAIN="beam-test-ambient-override")
    yield overridden, baseline
    assert not marker.exists(), "an ambient Elan override selected a foreign lean"


def test_doctor_ignores_ambient_elan_overrides(installations, ambient_elan, project):
    overridden, baseline = ambient_elan
    arguments = ["--root", str(project), "doctor"]
    expected = run(installations.cli, *arguments, env=baseline, cwd=project)
    assert expected.returncode == 0 and expected.stdout, expected
    actual = run(installations.cli, *arguments, env=overridden, cwd=project)
    assert (actual.returncode, actual.stdout, actual.stderr) == (0, expected.stdout, expected.stderr)


def test_owner_serves_and_answers_a_probe_under_ambient_elan_overrides(installations, ambient_elan, tmp_path, project):
    overridden, _ = ambient_elan
    cli, root = installations.cli, str(project)
    with serving(cli, project, overridden, tmp_path / "owner.log"):
        updated = run(cli, "--root", root, "update", "Smoke.lean", env=overridden, cwd=project)
        assert updated.returncode == 0, updated
        version = decode_json(updated.stdout.encode())["result"]["version"]
        probe = run(
            cli, "--root", root, "run-at", "Smoke.lean", str(version), "2", "0", "--", "#check smoke",
            env=overridden, cwd=project,
        )  # fmt: skip
        assert probe.returncode == 0, probe
        response = decode_json(probe.stdout.encode())
        assert response["ok"] is True and response["result"]["success"] is True, response


def test_doctor_reports_the_installations_own_components(installations, env, project):
    doctor = run(installations.cli, "--root", str(project), "doctor", env=env, cwd=project)
    assert doctor.returncode == 0, doctor
    assert installations.target["lean"] in doctor.stdout, doctor.stdout
    assert str(installations.g / installations.target["plugin"]) in doctor.stdout, doctor.stdout


@pytest.mark.parametrize("flag", ["--beam-cli", "--lean-cmd", "--lean-plugin"])
def test_mcp_frontend_rejects_runtime_component_flags(installations, env, project, flag):
    refused = run(installations.mcp, flag, str(installations.h_cli), env=env, cwd=project)
    assert refused.returncode == 1, refused
    assert f"unexpected lean-beam-mcp argument '{flag}'" in refused.stderr, refused.stderr


def test_daemon_rejects_a_foreign_lean_command(installations, env, project, foreign):
    refused = run(
        installations.daemon,
        "--root",
        str(project),
        "--workspace-id",
        "fixture",
        "--lean-cmd",
        str(foreign.root / "bin/lean"),
        env=env,
        cwd=project,
    )
    assert refused.returncode == 1, refused
    assert "unexpected Beam daemon argument '--lean-cmd'" in refused.stderr, refused.stderr


def test_daemon_rejects_a_forged_configuration_identity(installations, env, project):
    forged = run(
        installations.daemon,
        "--root",
        str(project),
        "--workspace-id",
        "fixture",
        "--daemon-id",
        "forged",
        "--config-hash",
        "foreign",
        env=env,
        cwd=project,
    )
    assert forged.returncode == 1, forged
    assert "does not belong" in forged.stderr, forged.stderr


def test_lake_helper_refuses_a_foreign_lean_command(installations, checkout_binary, env, project, foreign):
    helper = run(
        checkout_binary("beam-lake-helper-client-fixture"),
        str(installations.daemon),
        "server-env",
        env=env,
        cwd=project,
        input=json.dumps({"root": str(project), "leanCmd": str(foreign.root / "bin/lean")}),
    )
    assert helper.returncode == 0, helper
    response = decode_json(helper.stdout.encode("utf-8"))
    assert response["ok"] is False, response
    assert response["error"]["message"] == "Lake helper components are fixed by its installation", response


@pytest.fixture
def owned_session(installations, env, tmp_path, project):
    """An independent installation H owns a serving session for the project."""

    @contextmanager
    def session():
        with serving(installations.h_cli, project, env, tmp_path / "owner.log") as owner:
            update = run(installations.h_cli, "--root", str(project), "update", "Smoke.lean", env=env, cwd=project)
            assert update.returncode == 0 and "version" in update.stdout, update
            (registry,) = tmp_path.rglob("beam-daemon.json")
            yield owner, registry

    return session


def test_independent_installation_cannot_attach_to_a_serving_session(
    installations, env, tmp_path, project, owned_session
):
    with owned_session() as (owner, registry):
        descriptor_bytes = registry.read_bytes()
        denied = run(installations.cli, "--root", str(project), "update", "Smoke.lean", env=env, cwd=project)
        assert denied.returncode != 0, denied
        assert "config" in denied.stderr.lower(), denied.stderr
        assert owner.poll() is None, (tmp_path / "owner.log").read_text()
        assert registry.read_bytes() == descriptor_bytes


@pytest.mark.parametrize("command", ["stop", "recover"])
def test_control_is_owned_by_the_installation_even_when_the_caller_cannot_validate_itself(
    installations, env, tmp_path, project, foreign, owned_session, restore_after, command
):
    g, h = installations.g, installations.h
    plugin, manifest = g / installations.target["plugin"], g / "manifest.json"
    restore_after(plugin, manifest)
    with owned_session() as (owner, registry):
        descriptor_bytes = registry.read_bytes()
        descriptor = decode_json(descriptor_bytes)
        # G now selects a target it has no runtime for and has lost its own plugin and provenance.
        (project / "lean-toolchain").write_text(str(foreign.root) + "\n")
        assert run(installations.cli, "--root", str(project), "doctor", env=env, cwd=project).returncode != 0
        plugin.unlink()
        manifest.write_text("broken foreign provenance\n", encoding="utf-8")
        assert run(installations.cli, "--root", str(project), "doctor", env=env, cwd=project).returncode != 0
        arguments = ("stop",) if command == "stop" else ("recover", "--generation", descriptor["daemonId"])
        refused = run(installations.cli, "--root", str(project), *arguments, env=env, cwd=project)
        assert refused.returncode != 0, refused
        error = decode_json(refused.stdout.encode())["error"]
        assert error["code"] == "sessionInstallationMismatch", error
        assert error["data"]["installation_root"] == str(h.resolve()), error
        assert error["data"]["current_installation_root"] == str(g.resolve()), error
        assert error["data"]["generation"] == descriptor["daemonId"], error
        assert shlex.split(refused.stderr.splitlines()[-1]) == [
            error["data"]["remedy_command"]["executable"],
            *error["data"]["remedy_command"]["arguments"],
        ]
        assert owner.poll() is None, (tmp_path / "owner.log").read_text()
        assert registry.read_bytes() == descriptor_bytes


@pytest.mark.parametrize("record", ["missing", "broken"], ids=["manifest-missing", "manifest-broken"])
def test_owning_installation_stops_its_session_without_its_plugin_selector_or_manifest(
    installations, env, tmp_path, project, foreign, owned_session, restore_after, record
):
    h = installations.h
    plugin, manifest = h / installations.target["plugin"], h / "manifest.json"
    restore_after(plugin, manifest)
    with owned_session() as (owner, _registry):
        (project / "lean-toolchain").write_text(str(foreign.root) + "\n")
        plugin.unlink()
        if record == "missing":
            manifest.unlink()
        else:
            manifest.write_text("broken provenance\n", encoding="utf-8")
        stopped = run(installations.h_cli, "--root", str(project), "stop", env=env, cwd=project)
        assert stopped.returncode == 0, stopped
        assert owner.wait(timeout=30) == 0, (tmp_path / "owner.log").read_text()
