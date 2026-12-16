# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The installed CLI edit loop: sync, save and reopen (C11).

Each case copies the session's pre-built `W` project (`w_project`). Not owned here: output-hash
invalidation and an inherited search path under real Lake (`broker.save-lake.*`); save verdicts, including
the standalone refusal (`broker.save-verdict.*`); publication transactions,
hash obstruction and unrelated-hash preservation (`broker.publication.*`), which `save` and
`close-save` share through `Publication.create`; the import-basis matrix (`broker.save-import.*`);
CLI field shapes and progress (`cli.*`, `broker.open-docs.*`); Lake replay of Beam's trace
(`test_save_replay.py`).
"""

from beam_test.scratch import sha256_file


def digests(paths):
    return {path: sha256_file(path) for path in paths}


def test_the_cli_edit_loop_syncs_saves_and_reopens(w_project, loopback):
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
