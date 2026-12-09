# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Installed saves meet real Lake: output hashes, an inherited search path, and the CLI edit loop (C11).

Each case copies the session's pre-built `W` project (`w_project`). Not owned here: save verdicts, including
the standalone refusal (`broker.save-verdict.*`); publication transactions,
hash obstruction and unrelated-hash preservation (`broker.publication.*`), which `save` and
`close-save` share through `Publication.create`; the import-basis matrix (`broker.save-import.*`);
CLI field shapes and progress (`cli.*`, `broker.open-docs.*`); Lake replay of Beam's trace
(`test_save_replay.py`).
"""

import pytest
from beam_test.fixture_files import sha256_file
from beam_test.installed_project import W_PROVIDERS

pytestmark = pytest.mark.integration

OUTPUTS = ("olean", "ilean", "c", "olean_server", "olean_private", "ir", "ir_sig", "bc")


def digests(paths):
    return {path: sha256_file(path) for path in paths}


@pytest.mark.parametrize("kind", W_PROVIDERS)
def test_a_checkpoint_invalidates_output_hashes_before_an_unchanged_consumer_builds(w_project, kind):
    """*Catches* a save that leaves Lake's cached output hashes in place, so Lake reuses an
    unchanged consumer of a weakened provider. A `module` provider writes more outputs."""
    provider, consumer = ("Provider", "Consumer") if kind == "ordinary" else ("ModuleProvider", "ModuleConsumer")
    consumer_files = [w_project.root / f"W/{consumer}.lean", *w_project.module_artifacts(f"W.{consumer}")]
    consumer_before = digests(consumer_files)
    hashes = [path for path in w_project.module_artifacts(f"W.{provider}") if path.suffix == ".hash"]
    assert hashes, "the template build must leave output hashes for Lake to trust"
    olean = w_project.root / f".lake/build/lib/lean/W/{provider}.olean"
    olean_before = digests([olean])
    weakened = W_PROVIDERS[kind].replace("value_eq : value = 7 := rfl", "value_eq : True := by trivial")
    # Change only the provider source, before its first open in Beam.
    w_project.write({f"W/{provider}.lean": weakened})
    with w_project.owner():
        synced = w_project.ok("sync", f"W/{provider}.lean")
        assert synced["readiness"]["save_ready"] is True, synced
        saved = w_project.ok("save", f"W/{provider}.lean")
    written = {key for key in OUTPUTS if key in saved}
    if kind == "module":
        assert {"olean_server", "olean_private", "ir", "ir_sig"} <= written, saved
    # Otherwise Lake would rebuild the provider itself and the verdict below would say nothing.
    assert saved["olean"] == str(olean) and digests([olean]) != olean_before, saved
    assert digests(consumer_files) == consumer_before, "the checkpoint changed the consumer"
    # An ordinary incremental build: no clean, forced rebuild or hash repair precedes the verdict.
    verdict = w_project.lake_run("build", f"W.{consumer}", check=False)
    assert verdict.returncode != 0, ("Lake reused the unchanged consumer of a weakened provider", saved, verdict)
    assert "type mismatch" in (verdict.stdout + verdict.stderr).lower(), verdict


def test_a_save_under_an_inherited_search_path_is_trusted_by_lake(w_project):
    """*Catches* an inherited `LEAN_PATH` changing the import basis a save records, as under
    `lake env lean-beam serve`, where Lake prepends the project's own library directory again.
    The edit makes the template's `W.B` outputs stale, so only the saved checkpoint satisfies
    `--no-build`."""
    olean = w_project.root / ".lake/build/lib/lean/W/B.olean"
    olean_before = digests([olean])
    w_project.write({"W/B.lean": "import W.A\ndef b : Nat := a + 1\n"})
    with w_project.owner(LEAN_PATH=str(w_project.root / ".lake/build/lib/lean")):
        w_project.ok("save", "W/B.lean")
        w_project.ok("refresh", "W/B.lean")
        saved = w_project.ok("save", "W/B.lean")
    assert saved["olean"] == str(olean) and digests([olean]) != olean_before, saved
    w_project.lake_run("build", "--no-build", "W.B")


def test_the_cli_edit_loop_syncs_saves_and_reopens(w_project):
    """*Catches* a broken composition of the installed CLI edit loop: a probe that reads a stale
    version, a sync that bumps an unchanged file, a save that writes no checkpoint, or a reopen
    after close that reads stale text. Lake trusting the checkpoint is `test_save_replay.py`'s."""
    path = "W/Value.lean"
    olean = w_project.root / ".lake/build/lib/lean/W/Value.olean"
    olean_before = digests([olean])

    def probe(version):
        result = w_project.ok("run-at", path, str(version), "1", "2", "#eval bVal")
        return [message["text"] for message in result["messages"]]

    with w_project.owner():
        opened = w_project.ok("update", path)["version"]
        assert probe(opened) == ["1"]
        w_project.write({path: "def bVal : Nat := 2\n"})
        synced = w_project.ok("sync", path)
        assert (synced["version"], synced["readiness"]["save_ready"]) == (opened + 1, True), synced
        assert probe(synced["version"]) == ["2"]
        saved = w_project.ok("save", path)
        assert saved["version"] == synced["version"], saved
        assert saved["olean"] == str(olean) and digests([olean]) != olean_before, saved
        w_project.write({path: "def bVal : Nat := 3\n"})
        edited = w_project.ok("sync", path)["version"]
        assert edited == synced["version"] + 1
        assert w_project.ok("sync", path)["version"] == edited, "an unchanged sync must keep the version"
        refreshed = w_project.ok("refresh", path)
        assert refreshed["readiness"]["save_ready"] is True, refreshed
        assert probe(refreshed["version"]) == ["3"]
        w_project.ok("close", path)
        assert probe(w_project.ok("update", path)["version"]) == ["3"]
