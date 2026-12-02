#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Author: Emilio J. Gallego Arias

beam_test_realpath() {
  python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1"
}

# Every root is registered in the allocator's shell, before a caller can use it.
beam_test_owned_tmp_roots=()
beam_test_owned_tmp_ids=()

beam_test_tmp_id() {
  python3 -c 'import os,sys; s=os.lstat(sys.argv[1]); print(s.st_dev, s.st_ino)' "$1"
}

beam_test_tmp_root() {
  python3 - "${BEAM_TEST_TMP_ROOT:-/tmp}" <<'PYTHON'
from pathlib import Path
import sys

requested = Path(sys.argv[1])
if not requested.is_absolute() or not requested.is_dir():
    sys.exit(f"BEAM_TEST_TMP_ROOT must be an existing absolute directory: {requested}")

def has_git_layout(path):
    return (path / "HEAD").is_file() and (path / "objects").is_dir()

def is_checkout(path):
    marker = path / ".git"
    if marker.is_file():
        with marker.open("rb") as stream:
            return stream.read(8) == b"gitdir: "
    return has_git_layout(marker) or has_git_layout(path)

root = requested.resolve()
if any(is_checkout(parent) for parent in (root, *root.parents)):
    sys.exit(f"BEAM_TEST_TMP_ROOT must not be inside a Git checkout: {root}")
print(requested if requested == Path("/tmp") else root)
PYTHON
}

beam_test_mktemp_dir() {
  local result_name="$1" prefix="$2"
  local base allocated identity
  base="$(beam_test_tmp_root)" || return
  allocated="$(mktemp -d "$base/$prefix-XXXXXX")" || return
  identity="$(beam_test_tmp_id "$allocated")" || return
  beam_test_owned_tmp_roots+=("$allocated")
  beam_test_owned_tmp_ids+=("$identity")
  printf -v "$result_name" '%s' "$allocated"
}

beam_test_expect_owned_tmp_dir() {
  local path="$1" owned matched index=0
  for owned in ${beam_test_owned_tmp_roots[@]+"${beam_test_owned_tmp_roots[@]}"}; do
    if [ "$path" = "$owned" ] && [ ! -L "$path" ]; then
      matched="$(beam_test_tmp_id "$path")" || break
      if [ "$matched" = "${beam_test_owned_tmp_ids[$index]}" ]; then
        return 0
      fi
    fi
    index=$((index + 1))
  done
  echo "refusing to touch unexpected temp dir: $path" >&2
  exit 1
}

beam_test_expect_path_within_owned_tmp_dir() {
  local path="$1" root="$2"
  beam_test_expect_owned_tmp_dir "$root"
  python3 - "$path" "$root" <<'PYTHON' || exit 1
from pathlib import Path
import sys

path, root = map(Path, sys.argv[1:])
# A leaf symlink may be unlinked. Never walk through a linked parent outside the fixture.
if path == root:
    sys.exit(0)
if ".." in path.parts or not path.is_relative_to(root) or not path.parent.resolve().is_relative_to(root.resolve()):
    sys.exit(f"refusing to touch path outside temp root {root}: {path}")
PYTHON
}

beam_test_remove_owned_tmp_tree() {
  local path="$1"
  shift
  beam_test_expect_owned_tmp_dir "$path" "$@"
  rm -rf -- "$path"
}

beam_test_remove_tmp_tree_within_owned_tmp_dir() {
  local path="$1"
  local root="$2"
  shift 2
  beam_test_expect_path_within_owned_tmp_dir "$path" "$root" "$@"
  rm -rf -- "$path"
}

# Successful fixtures release their scratch tree; failed fixtures keep evidence after owner cleanup.
# Return the original failure, or a cleanup error when the fixture itself succeeded.
beam_test_finish_workspace() {
  local result="$1"
  local path="$2"
  shift 2
  beam_test_expect_owned_tmp_dir "$path" "$@"
  if [ "$result" -ne 0 ]; then
    printf 'retained failed test workspace (exit %s): %s\n' "$result" "$path" >&2 || true
    return "$result"
  fi
  beam_test_remove_owned_tmp_tree "$path" "$@"
}
