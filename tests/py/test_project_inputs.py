# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

from pathlib import Path

import pytest
from beam_test.project_inputs import SAVE_PROJECT_INPUTS, snapshot_inputs, snapshot_save_project

pytestmark = pytest.mark.unit


def test_snapshot_copies_only_declared_source_files(tmp_path):
    source = tmp_path / "source"
    files = {
        "W/Main.lean": b"def x := 3\n",
        "lean-toolchain": b"test-sdk\n",
        ".beam/session.json": b"runtime session",
        ".lake/build/old.olean": b"warm output",
        "W/Local.lean": b"untracked source",
    }
    for name, data in files.items():
        path = source / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)

    destination = tmp_path / "project"
    snapshot_inputs(source, destination, ["W/Main.lean", "lean-toolchain"])

    assert {
        str(path.relative_to(destination)): path.read_bytes() for path in destination.rglob("*") if path.is_file()
    } == {"W/Main.lean": b"def x := 3\n", "lean-toolchain": b"test-sdk\n"}


@pytest.mark.parametrize("name", ["../external", "W/../external", ".beam/config", "W/.lake/cache", ".git/config"])
def test_snapshot_rejects_escaping_or_generated_paths(tmp_path, name):
    source = tmp_path / "source"
    source.mkdir()
    destination = tmp_path / "project"
    with pytest.raises(ValueError, match="inadmissible project fixture input"):
        snapshot_inputs(source, destination, [name])
    assert not destination.exists()


@pytest.mark.parametrize("linked_directory", [False, True], ids=["file-link", "directory-link"])
def test_snapshot_rejects_links_in_declared_inputs(tmp_path, linked_directory):
    source = tmp_path / "source"
    source.mkdir()
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "Main.lean").write_bytes(b"outside checkout")
    if linked_directory:
        (source / "W").symlink_to(outside, target_is_directory=True)
        name, reason = "W/Main.lean", "parent is not a real directory"
    else:
        (source / "Main.lean").symlink_to(outside / "Main.lean")
        name, reason = "Main.lean", "not a regular file"

    destination = tmp_path / "project"
    with pytest.raises(ValueError, match=reason):
        snapshot_inputs(source, destination, [name])
    assert not destination.exists()


def test_save_project_declares_exactly_its_source_inputs(tmp_path):
    # Lake writes lake-manifest.json, .lake, and Beam's .beam; every other file is fixture input.
    source = Path(__file__).resolve().parents[2] / "tests/save_olean_project"
    generated = {".beam", ".lake", "lake-manifest.json"}
    present = {
        path.relative_to(source).as_posix()
        for path in source.rglob("*")
        if not path.is_dir() and not generated.intersection(path.relative_to(source).parts)
    }
    assert set(SAVE_PROJECT_INPUTS) == present
    destination = tmp_path / "project"
    snapshot_save_project(source, destination)
    assert {path.relative_to(destination).as_posix() for path in destination.rglob("*") if path.is_file()} == present
