#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Author: Emilio J. Gallego Arias

beam_test_realpath() {
  python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1"
}

# Parent directory for owned test temp trees: `/tmp` unless BEAM_TEST_TMP_ROOT names another
# existing absolute directory, for hosts where `/tmp` is a small tmpfs. It must not be inside a
# source checkout, because installer fixtures copy the checkout.
beam_test_tmp_root() {
  local root="${BEAM_TEST_TMP_ROOT:-/tmp}"
  case "$root" in
    /*) ;;
    *)
      echo "BEAM_TEST_TMP_ROOT must be an absolute path: $root" >&2
      return 1
      ;;
  esac
  if [ ! -d "$root" ]; then
    echo "BEAM_TEST_TMP_ROOT is not an existing directory: $root" >&2
    return 1
  fi
  root="$(cd -P "$root" && pwd)"
  if [ -e "$root/.git" ] || git -C "$root" rev-parse --is-inside-work-tree > /dev/null 2>&1; then
    echo "BEAM_TEST_TMP_ROOT must not be inside a Git checkout: $root" >&2
    return 1
  fi
  printf '%s\n' "$root"
}

# Create an owned temp tree whose name the guards below accept for the same prefix.
beam_test_mktemp_dir() {
  local prefix="$1"
  local root
  root="$(beam_test_tmp_root)" || return 1
  mktemp -d "$root/$prefix-XXXXXX"
}

beam_test_tmp_prefix_matches() {
  if [ "$#" -lt 2 ]; then
    return 1
  fi
  local path="$1"
  shift
  local prefix base=""
  if [ -n "${BEAM_TEST_TMP_ROOT:-}" ]; then
    base="$(beam_test_tmp_root)" || return 1
  fi
  for prefix in "$@"; do
    case "$path" in
      /tmp/"$prefix"-*|/tmp/beam-validate-*/tmp/"$prefix"-*)
        return 0
        ;;
    esac
    if [ -n "$base" ]; then
      case "$path" in
        "$base"/"$prefix"-*)
          return 0
          ;;
      esac
    fi
  done
  return 1
}

beam_test_expect_owned_tmp_dir() {
  if [ "$#" -lt 2 ]; then
    echo "missing temp guard prefix for: ${1:-<missing>}" >&2
    exit 1
  fi
  local path="$1"
  shift
  if beam_test_tmp_prefix_matches "$path" "$@"; then
    return 0
  fi
  echo "refusing to touch unexpected temp dir: $path" >&2
  exit 1
}

beam_test_expect_path_within_owned_tmp_dir() {
  if [ "$#" -lt 3 ]; then
    echo "missing temp path guard arguments" >&2
    exit 1
  fi
  local path="$1"
  local root="$2"
  shift 2
  beam_test_expect_owned_tmp_dir "$root" "$@"
  case "$path" in
    "$root"|"$root"/*)
      ;;
    *)
      echo "refusing to touch path outside temp root $root: $path" >&2
      exit 1
      ;;
  esac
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
