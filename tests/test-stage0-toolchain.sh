#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Author: Emilio J. Gallego Arias

set -euo pipefail

unset CDPATH
cd "$(dirname "$0")/.."
# shellcheck source=tests/lib/test-env.sh
. tests/lib/test-env.sh
beam_test_configure_env construction
# shellcheck source=tests/lib/assertions.sh
. tests/lib/assertions.sh
# shellcheck source=tests/lib/install-fixtures.sh
. tests/lib/install-fixtures.sh
# shellcheck source=tests/lib/wait.sh
. tests/lib/wait.sh

toolchain="${BEAM_STAGE0_TOOLCHAIN:-lean4-stage0}"
beam_test_require_tools python3 elan git rsync mktemp
beam_test_mktemp_dir tmp_root beam-stage0-smoke
stage0_owner_pid=""

# shellcheck disable=SC2329 # Invoked via trap cleanup EXIT.
cleanup() {
  if [ -n "$stage0_owner_pid" ] && ! beam_test_reap_owner "$stage0_owner_pid"; then
    echo "stage0 owner teardown failed; retained $tmp_root" >&2
    return 1
  fi
  beam_test_remove_owned_tmp_tree "$tmp_root"
}
trap cleanup EXIT
beam_test_configure_env construction "$tmp_root"

host_elan_home="${ELAN_HOME:-}"
if ! host_toolchain_dir_for "$host_elan_home" "$toolchain" >/dev/null; then
  beam_test_host_skip stage0-toolchain "link the installed stage0 SDK as $toolchain in the host Elan store"
  exit 0
fi
beam_test_require_loopback
beam_test_preflight filesystem "$tmp_root" --symlinks
pinned_selector="$(cat lean-toolchain)"
beam_test_seed_elan_home "$HOME/.elan" "$host_elan_home" require "$pinned_selector" "$toolchain"
export ELAN_HOME="$HOME/.elan"
pinned_sdk="$(host_toolchain_dir_for "$ELAN_HOME" "$pinned_selector")"
beam_test_require_sdk_executables "$pinned_sdk" "$pinned_selector"
selected_sdk="$(host_toolchain_dir_for "$ELAN_HOME" "$toolchain")"
if [ ! -x "$selected_sdk/bin/lean" ] || [ ! -x "$selected_sdk/bin/lake" ]; then
  beam_test_host_skip stage0-toolchain "link a stage0 SDK with executable bin/lean and bin/lake as $toolchain"
  exit 0
fi

install_root="$tmp_root/install-root"
project_root="$tmp_root/project"
BEAM_INSTALL_ROOT="$install_root" \
  bash scripts/install-beam.sh --dont-ask --custom-toolchain "$toolchain" >/dev/null

beam_test_configure_env execution "$tmp_root"
beam_script="$HOME/.local/bin/lean-beam"
rsync -a --exclude='.beam/' --exclude='.lake/' tests/save_olean_project/ "$project_root"/
printf '%s\n' "$toolchain" > "$project_root/lean-toolchain"

doctor_out="$("$beam_script" --root "$project_root" doctor)"

assert_output_contains "stage0 custom toolchain doctor output" "$doctor_out" "project target: $toolchain"
assert_output_contains "stage0 custom toolchain doctor output" "$doctor_out" 'target membership: present'
assert_output_contains "stage0 custom toolchain doctor output" "$doctor_out" 'installation root: '

stage0_owner_err="$tmp_root/stage0-owner.err"
"$beam_script" --root "$project_root" serve \
  >/dev/null 2>"$stage0_owner_err" &
stage0_owner_pid="$!"
if ! wait_for_file_text "$stage0_owner_err" "serving Beam session" "stage0 session owner" 600 0.1; then
  exit 1
fi
beam_test_stop_session "$beam_script" "$project_root"
wait_for_exit "$stage0_owner_pid" "stage0 session owner" 120 0.1
owner_exit=0
wait "$stage0_owner_pid" || owner_exit=$?
stage0_owner_pid=""
exit "$owner_exit"
