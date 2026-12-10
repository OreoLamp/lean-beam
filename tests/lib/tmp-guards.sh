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
  python3 -E -S "${BASH_SOURCE[0]%/*}/../beam_test/legacy.py" \
    env scratch-base "${BEAM_TEST_TMP_ROOT:-/tmp}"
}

beam_test_mktemp_dir() {
  local result_name="$1" prefix="$2"
  local base allocated identity status
  base="$(beam_test_tmp_root)" || return
  allocated="$(mktemp -d "$base/$prefix-XXXXXX")" || {
    status=$?
    echo "could not allocate scratch under $base; check available space, inodes and permissions" >&2
    return "$status"
  }
  status=0
  if identity="$(beam_test_tmp_id "$allocated")"; then
    printf -v "$result_name" '%s' "$allocated" || status=$?
  else
    status=$?
  fi
  if [ "$status" -ne 0 ]; then
    # This directory has just been allocated and is still empty. Never recurse here.
    rmdir -- "$allocated" || echo "could not roll back scratch allocation: $allocated" >&2
    return "$status"
  fi
  beam_test_owned_tmp_roots+=("$allocated")
  beam_test_owned_tmp_ids+=("$identity")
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
