# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Installed saves meet real Lake: output hashes, an inherited search path, and the CLI edit loop (C11).

Each case copies one module-scoped, pre-built project. Not owned here: save verdicts, including
the standalone refusal (`broker.save-verdict.*`); publication transactions,
hash obstruction and unrelated-hash preservation (`broker.publication.*`), which `save` and
`close-save` share through `Publication.create`; the import-basis matrix (`broker.save-import.*`);
CLI field shapes and progress (`cli.*`, `broker.open-docs.*`); Lake replay of Beam's trace
(`test_save_replay.py`).
"""

import hashlib

import pytest

pytestmark = pytest.mark.integration

PROVIDERS = {
    "ordinary": "namespace Provider\ndef value : Nat := 7\ntheorem value_eq : value = 7 := rfl\nend Provider\n",
    "module": (
        "module\n\nnamespace ModuleProvider\n@[expose] public def value : Nat := 7\n"
        "public theorem value_eq : value = 7 := rfl\nend ModuleProvider\n"
    ),
}
TEMPLATE = {
    "W.lean": "import W.B\nimport W.Value\nimport W.Consumer\nimport W.ModuleConsumer\n",
    "W/A.lean": "def a : Nat := 1\n",
    "W/B.lean": "import W.A\ndef b : Nat := a\n",
    "W/Value.lean": "def bVal : Nat := 1\n",
    "W/Provider.lean": PROVIDERS["ordinary"],
    "W/Consumer.lean": "import W.Provider\nexample : Provider.value = 7 := Provider.value_eq\n",
    "W/ModuleProvider.lean": PROVIDERS["module"],
    "W/ModuleConsumer.lean": "import W.ModuleProvider\nexample : ModuleProvider.value = 7 := ModuleProvider.value_eq\n",
}
OUTPUTS = ("olean", "ilean", "c", "olean_server", "olean_private", "ir", "ir_sig", "bc")


@pytest.fixture(scope="module")
def built_template(installed_runtime, tmp_path_factory, repo_selector):
    """One `lake build` of every module the cases use; cases copy it and never change it."""
    template = installed_runtime.project(tmp_path_factory.mktemp("save-template"), toolchain=repo_selector)
    template.project(TEMPLATE)
    return template.root


@pytest.fixture
def project(installed_runtime, tmp_path, repo_selector, built_template):
    return installed_runtime.project(tmp_path, toolchain=repo_selector, template=built_template)


def digests(paths):
    return {path: hashlib.sha256(path.read_bytes()).hexdigest() for path in paths}


def module_files(project, name):
    build = project.root / ".lake/build"
    return sorted(path for directory in (build / "lib/lean/W", build / "ir/W") for path in directory.glob(name + ".*"))


@pytest.mark.parametrize("kind", PROVIDERS)
def test_a_checkpoint_invalidates_output_hashes_before_an_unchanged_consumer_builds(project, kind):
    """*Catches* a save that leaves Lake's cached output hashes in place, so Lake reuses an
    unchanged consumer of a weakened provider. A `module` provider writes more outputs."""
    provider, consumer = ("Provider", "Consumer") if kind == "ordinary" else ("ModuleProvider", "ModuleConsumer")
    consumer_files = [project.root / f"W/{consumer}.lean", *module_files(project, consumer)]
    consumer_before = digests(consumer_files)
    hashes = [path for path in module_files(project, provider) if path.suffix == ".hash"]
    assert hashes, "the template build must leave output hashes for Lake to trust"
    olean = project.root / f".lake/build/lib/lean/W/{provider}.olean"
    olean_before = digests([olean])
    weakened = PROVIDERS[kind].replace("value_eq : value = 7 := rfl", "value_eq : True := by trivial")
    # Change only the provider source, before its first open in Beam.
    project.write({f"W/{provider}.lean": weakened})
    with project.owner():
        synced = project.ok("sync", f"W/{provider}.lean")
        assert synced["readiness"]["save_ready"] is True, synced
        saved = project.ok("save", f"W/{provider}.lean")
    written = {key for key in OUTPUTS if key in saved}
    if kind == "module":
        assert {"olean_server", "olean_private", "ir", "ir_sig"} <= written, saved
    # Otherwise Lake would rebuild the provider itself and the verdict below would say nothing.
    assert saved["olean"] == str(olean) and digests([olean]) != olean_before, saved
    assert digests(consumer_files) == consumer_before, "the checkpoint changed the consumer"
    # An ordinary incremental build: no clean, forced rebuild or hash repair precedes the verdict.
    verdict = project.lake_run("build", f"W.{consumer}", check=False)
    assert verdict.returncode != 0, ("Lake reused the unchanged consumer of a weakened provider", saved, verdict)
    assert "type mismatch" in (verdict.stdout + verdict.stderr).lower(), verdict


def test_a_save_under_an_inherited_search_path_is_trusted_by_lake(project):
    """*Catches* an inherited `LEAN_PATH` changing the import basis a save records, as under
    `lake env lean-beam serve`, where Lake prepends the project's own library directory again.
    The edit makes the template's `W.B` outputs stale, so only the saved checkpoint satisfies
    `--no-build`."""
    olean = project.root / ".lake/build/lib/lean/W/B.olean"
    olean_before = digests([olean])
    project.write({"W/B.lean": "import W.A\ndef b : Nat := a + 1\n"})
    with project.owner(LEAN_PATH=str(project.root / ".lake/build/lib/lean")):
        project.ok("save", "W/B.lean")
        project.ok("refresh", "W/B.lean")
        saved = project.ok("save", "W/B.lean")
    assert saved["olean"] == str(olean) and digests([olean]) != olean_before, saved
    project.lake_run("build", "--no-build", "W.B")


def test_the_cli_edit_loop_syncs_saves_and_reopens(project):
    """*Catches* a broken composition of the installed CLI edit loop: a probe that reads a stale
    version, a sync that bumps an unchanged file, a save that writes no checkpoint, or a reopen
    after close that reads stale text. Lake trusting the checkpoint is `test_save_replay.py`'s."""
    path = "W/Value.lean"
    olean = project.root / ".lake/build/lib/lean/W/Value.olean"
    olean_before = digests([olean])

    def probe(version):
        result = project.ok("run-at", path, str(version), "1", "2", "#eval bVal")
        return [message["text"] for message in result["messages"]]

    with project.owner():
        opened = project.ok("update", path)["version"]
        assert probe(opened) == ["1"]
        project.write({path: "def bVal : Nat := 2\n"})
        synced = project.ok("sync", path)
        assert (synced["version"], synced["readiness"]["save_ready"]) == (opened + 1, True), synced
        assert probe(synced["version"]) == ["2"]
        saved = project.ok("save", path)
        assert saved["version"] == synced["version"], saved
        assert saved["olean"] == str(olean) and digests([olean]) != olean_before, saved
        project.write({path: "def bVal : Nat := 3\n"})
        edited = project.ok("sync", path)["version"]
        assert edited == synced["version"] + 1
        assert project.ok("sync", path)["version"] == edited, "an unchanged sync must keep the version"
        refreshed = project.ok("refresh", path)
        assert refreshed["readiness"]["save_ready"] is True, refreshed
        assert probe(refreshed["version"]) == ["3"]
        project.ok("close", path)
        assert probe(project.ok("update", path)["version"]) == ["3"]
