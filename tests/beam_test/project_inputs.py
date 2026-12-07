# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Copy only declared project inputs. Cases that need warm state build it after copying."""

import shutil
import stat
from pathlib import Path

SAVE_PROJECT_INPUTS = (
    "CheckModuleB.lean",
    "CheckModuleBNative.lean",
    "CommandA.lean",
    "GoalSmoke.lean",
    "McpConcurrency.lean",
    "PositionEmptyLine.lean",
    "PositionUtf16.lean",
    "SaveSmoke.lean",
    "SaveSmoke/A.lean",
    "SaveSmoke/B.lean",
    "SaveSmoke/ModuleB.lean",
    "SignatureHelp.lean",
    "TodoAgentSmoke.lean",
    "TodoCodeActionSmoke.lean",
    "TodoComplexSmoke.lean",
    "TodoProgressSmoke.lean",
    "TodoSmoke.lean",
    "lakefile.toml",
    "lean-toolchain",
)

_EXCLUDED = {"..", ".beam", ".lake", ".git"}


def snapshot_inputs(source: Path, destination: Path, inputs) -> None:
    """Copy regular files into a new owned tree. Reject symlinks, including parent directories."""
    if not stat.S_ISDIR(source.lstat().st_mode):
        raise ValueError(f"project fixture root is not a real directory: {source}")
    paths = []
    for name in inputs:
        path = Path(name)
        if path.anchor or not path.parts or _EXCLUDED.intersection(path.parts):
            raise ValueError(f"inadmissible project fixture input: {name}")
        for parent in reversed(path.parents):
            if parent.parts and not stat.S_ISDIR((source / parent).lstat().st_mode):
                raise ValueError(f"project fixture input parent is not a real directory: {parent}")
        if not stat.S_ISREG((source / path).lstat().st_mode):
            raise ValueError(f"project fixture input is not a regular file: {path}")
        paths.append(path)

    destination.mkdir(parents=True)
    for path in paths:
        target = destination / path
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source / path, target)


def snapshot_save_project(source: Path, destination: Path) -> None:
    snapshot_inputs(source, destination, SAVE_PROJECT_INPUTS)
