# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Workspace disposition preserves failures and only removes owned successful scratch trees."""

import json
import os
import shutil
import subprocess
import sys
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


def test_save_replay_retains_scenario_logs_on_failure(tmp_path, request):
    _check_save_replay_evidence(tmp_path, request)


def test_evidence_export_failure_preserves_original_result_and_workspace(tmp_path, request):
    _check_save_replay_evidence(tmp_path, request, export_fails=True)


def _check_save_replay_evidence(tmp_path, request, *, export_fails=False):
    # Exercise the real script and its EXIT cleanup; no Lean build or daemon is needed.
    names = [
        "build.log",
        "blocked-save.out",
        "blocked-save.err",
        "unsupported-save.out",
        "unsupported-save.err",
        "cancel-close-save.out",
        "cancel-close-save.err",
        "stale-trace-save.out",
        "stale-trace-save.err",
        "stale-sync.out",
        "stale-sync.err",
        "stale-save.out",
        "stale-save.err",
    ]
    root = tmp_path
    # The script allocates both its workspace and retained evidence below this test-owned base.
    # Register cleanup before it starts so assertion failures cannot leak either tree.
    scratch = root / "scratch"
    scratch.mkdir()
    request.addfinalizer(lambda: shutil.rmtree(scratch))
    binaries = root / "bin"
    binaries.mkdir()
    stub = """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
name = Path(sys.argv[0]).name
if name == 'cp':
    target = Path(sys.argv[-1]).parent.resolve()
    if os.environ['FIXTURE_BLOCK_EXPORT'] == '1' and target == Path(os.environ['FIXTURE_EVIDENCE_ROOT']).resolve():
        sys.stderr.write('fixture refused packet copy\\n')
        raise SystemExit(73)
    # Preserve the defensive wrapper's copy guard for every actual copy.
    os.execv(os.environ['FIXTURE_REAL_CP'], [os.environ['FIXTURE_REAL_CP'], *sys.argv[1:]])
elif name == 'elan':
    print(Path(sys.argv[0]).parent / sys.argv[-1])
elif '--version' in sys.argv or '--githash' in sys.argv:
    print('fixture SDK')
else:
    workspace = Path.cwd().parent
    Path(os.environ['FIXTURE_WORKSPACE_RECEIPT']).write_text(str(workspace))
    for name in json.loads(os.environ['FIXTURE_SCENARIO_LOGS']):
        path = workspace / 'evidence' / name
        if path.is_file():
            path.write_bytes((name + '\\n').encode() + b'\\x00raw')
    raise SystemExit(23)
"""
    for name in ["elan", "lean", "lake", "cp"]:
        command = binaries / name
        command.write_text(stub, encoding="utf-8")
        command.chmod(0o755)
    python = binaries / "python3"
    python.write_text(
        """#!/bin/sh
if [ "$#" -eq 4 ] && [ "$4" = loopback ]; then
    case "$3" in */host_skips.py) exit 0 ;; esac
fi
exec "$FIXTURE_REAL_PYTHON" "$@"
""",
        encoding="utf-8",
    )
    python.chmod(0o755)
    installation = root / "installation"
    (installation / "bin").mkdir(parents=True)
    wrapper = installation / "bin/lean-beam"
    wrapper.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    wrapper.chmod(0o755)
    selector = (ROOT / "tests/save_olean_project/lean-toolchain").read_text(encoding="utf-8").strip()
    (installation / "manifest.json").write_text(
        json.dumps(
            {
                "components": {
                    "targets": [
                        {
                            "toolchain": selector,
                            "lean": str(binaries / "lean"),
                            "daemon": "bin/lean-beam",
                            "plugin": "bin/lean-beam",
                        }
                    ]
                }
            }
        ),
        encoding="utf-8",
    )
    receipt = root / "workspace"
    env = startup_environment()
    env.update(
        PATH=str(binaries) + os.pathsep + env["PATH"],
        BEAM_TEST_TMP_ROOT=str(scratch),
        BEAM_TEST_INSTALLATION=str(installation),
        FIXTURE_WORKSPACE_RECEIPT=str(receipt),
        FIXTURE_SCENARIO_LOGS=json.dumps(names),
        FIXTURE_BLOCK_EXPORT="1" if export_fails else "0",
        FIXTURE_REAL_PYTHON=sys.executable,
        BEAM_TEST_EVIDENCE_ROOT=str(scratch / "exported evidence"),
        FIXTURE_EVIDENCE_ROOT=str(scratch / "exported evidence"),
        FIXTURE_REAL_CP=shutil.which("cp"),
    )
    result = subprocess.run(
        ["bash", "tests/test-beam-save-olean.sh"],
        check=False,
        cwd=ROOT,
        env=env,
        text=True,
        capture_output=True,
        timeout=30,
    )
    assert receipt.is_file(), result.stderr
    workspace = Path(receipt.read_text(encoding="utf-8"))
    assert workspace.parent.resolve() == scratch.resolve()
    assert workspace.name.startswith("beam-save-olean-")
    packet = scratch / "exported evidence" / workspace.name
    if export_fails:
        assert "fixture refused packet copy" in result.stderr
        assert "could not copy failure evidence" in result.stderr
        reported = result.stderr.split("original workspace remains at ", 1)[1].splitlines()[0]
        assert Path(reported).resolve() == workspace.resolve()
        assert list(packet.iterdir()) == []
        evidence = workspace / "evidence"
    else:
        evidence = packet
    assert result.returncode == 23, result.stderr
    for name in names:
        assert (evidence / name).read_bytes() == (name + "\n").encode() + b"\x00raw", name
    assert json.loads((evidence / "result.json").read_text(encoding="utf-8")) == {"exitCode": 23}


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


def test_project_creation_registers_the_root_in_its_callers_shell(tmp_path):
    result = subprocess.run(
        [
            "bash",
            "-ec",
            """
            . tests/lib/beam-wrapper-common.sh
            export BEAM_TEST_TMP_ROOT="$1"
            beam_test_mktemp_dir beam_wrapper_tmp_root beam-wrapper-suite
            beam_wrapper_prepare_project_root project fixture
            beam_test_stop_session() { printf '%s\\n' "$2"; }
            beam_wrapper_cleanup
            test ! -e "$project"
            """,
            "guard",
            str(tmp_path),
        ],
        check=False,
        cwd=ROOT,
        env=_child_env(),
        text=True,
        capture_output=True,
        timeout=10,
    )
    assert result.returncode == 0, result.stderr
    assert len(result.stdout.splitlines()) == 1
    assert Path(result.stdout.strip()).name == "fixture"
