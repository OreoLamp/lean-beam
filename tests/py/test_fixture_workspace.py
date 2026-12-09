# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Workspace disposition preserves failures and only removes owned successful scratch trees."""

import subprocess
from pathlib import Path

import pytest
from beam_test.test_env import startup_environment

pytestmark = pytest.mark.unit
ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "tests/lib/tmp-guards.sh"


def _child_env(**overrides):
    return {**startup_environment(), **overrides}


def finish(path, status, *, owned=True, failed_cleanup=False):
    script = """
set -eu
. "$1"
if [ "$4" = owned ]; then
    beam_test_owned_tmp_roots=("$2")
    beam_test_owned_tmp_ids=("$(beam_test_tmp_id "$2")")
fi
"""
    if failed_cleanup:
        script += "beam_test_remove_owned_tmp_tree() { return 57; }\n"
    script += """
trap 'fixture_status=$?; beam_test_finish_workspace "$fixture_status" "$2"; exit "$?"' EXIT
exit "$3"
"""
    return subprocess.run(
        ["bash", "-c", script, "workspace-test", str(HELPER), str(path), str(status), "owned" if owned else "unowned"],
        check=False,
        cwd=ROOT,
        env=_child_env(),
        text=True,
        capture_output=True,
        timeout=5,
    )


def test_success_removes_owned_workspace(tmp_path):
    path = tmp_path / "workspace"
    path.mkdir()
    (path / "evidence").write_text("source bytes", encoding="utf-8")
    result = finish(path, 0)
    assert result.returncode == 0, result.stderr
    assert not path.exists()


def test_failure_keeps_original_bytes_and_exit_status(tmp_path):
    path = tmp_path / "case"
    path.mkdir()
    (path / "evidence").write_bytes(b"original\x00bytes")
    result = finish(path, 23)
    assert result.returncode == 23
    assert str(path) in result.stderr
    assert (path / "evidence").read_bytes() == b"original\x00bytes"


def test_failed_success_cleanup_is_not_reported_as_success(tmp_path):
    result = finish(tmp_path, 0, failed_cleanup=True)
    assert result.returncode == 57
    assert tmp_path.exists()


def test_failed_case_does_not_attempt_destructive_cleanup(tmp_path):
    result = finish(tmp_path, 23, failed_cleanup=True)
    assert result.returncode == 23
    assert tmp_path.exists()


def test_unowned_path_is_rejected_without_changes(tmp_path):
    (tmp_path / "keep").write_text("keep", encoding="utf-8")
    result = finish(tmp_path, 0, owned=False)
    assert result.returncode != 0
    assert "refusing to touch" in result.stderr
    assert (tmp_path / "keep").read_text(encoding="utf-8") == "keep"


def test_descendant_guard_rejects_escape_and_allows_unlinking_the_leaf(tmp_path):
    result = subprocess.run(
        [
            "bash",
            "-ec",
            """
            . "$1"
            export BEAM_TEST_TMP_ROOT="$2"
            beam_test_mktemp_dir owned beam-guard
            mkdir "$2/sibling"
            ln -s "$2/sibling" "$owned/link"
            for target in "$owned/../sibling" "$owned/link/sentinel"; do
                if (beam_test_expect_path_within_owned_tmp_dir "$target" "$owned"); then
                    exit 99
                fi
            done
            beam_test_remove_tmp_tree_within_owned_tmp_dir "$owned/link" "$owned"
            test ! -L "$owned/link"
            test -d "$2/sibling"
            """,
            "guard",
            str(HELPER),
            str(tmp_path),
        ],
        check=False,
        cwd=ROOT,
        env=_child_env(BEAM_TEST_TMP_ROOT=str(tmp_path)),
        text=True,
        capture_output=True,
        timeout=10,
    )
    assert result.returncode == 0, result.stderr


def test_failed_identity_registration_removes_the_empty_allocation(tmp_path):
    result = subprocess.run(
        [
            "bash",
            "-ec",
            """
            . "$1"
            export BEAM_TEST_TMP_ROOT="$2"
            beam_test_tmp_id() { return 73; }
            beam_test_mktemp_dir owned beam-guard
            """,
            "guard",
            str(HELPER),
            str(tmp_path),
        ],
        check=False,
        cwd=ROOT,
        env=_child_env(BEAM_TEST_TMP_ROOT=str(tmp_path)),
        text=True,
        capture_output=True,
        timeout=10,
    )
    assert result.returncode == 73
    assert list(tmp_path.iterdir()) == []
