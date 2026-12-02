#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Author: Emilio J. Gallego Arias

beam_script=""
search_helper=""
beam_wrapper_tmp_root=""
declare -a beam_wrapper_managed_roots=()
declare -a beam_wrapper_managed_pids=()
beam_wrapper_last_owner_pid=""

# shellcheck source=tests/lib/wait.sh
. tests/lib/wait.sh
# shellcheck source=tests/lib/tmp-guards.sh
. tests/lib/tmp-guards.sh
# shellcheck source=tests/lib/test-env.sh
. tests/lib/test-env.sh
beam_test_configure_env startup

beam_wrapper_admit_installation() {
  local invocation_dir="$1" selector
  shift
  selector="$(cat tests/save_olean_project/lean-toolchain)" || return
  beam_test_admit_installation "$invocation_dir" --selector "$selector" "$@" || return
  beam_script="$BEAM_TEST_INSTALLATION/bin/lean-beam"
}

read_json_field() {
  python3 - "$1" "$2" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
value = data
for part in sys.argv[2].split("."):
    if isinstance(value, list):
        value = value[int(part)]
    else:
        value = value[part]
if isinstance(value, bool):
    print("true" if value else "false")
elif value is None:
    print("")
else:
    print(value)
PY
}

read_json_text_field() {
  python3 - "$1" <<'PY'
import json, os, sys
payload = json.loads(os.environ["BEAM_JSON_PAYLOAD"])
path = sys.argv[1]
value = payload
try:
    for part in path.split("."):
        if isinstance(value, list):
            value = value[int(part)]
        else:
            value = value[part]
except (KeyError, IndexError, ValueError, TypeError):
    print("")
    raise SystemExit(0)
if isinstance(value, bool):
    print("true" if value else "false")
elif value is None:
    print("")
else:
    print(value)
PY
}

json_text_has_field() {
  python3 - "$1" <<'PY'
import json, os, sys
payload = json.loads(os.environ["BEAM_JSON_PAYLOAD"])
value = payload
try:
    for part in sys.argv[1].split("."):
        if isinstance(value, list):
            value = value[int(part)]
        else:
            value = value[part]
except (KeyError, IndexError, ValueError, TypeError):
    raise SystemExit(1)
raise SystemExit(0)
PY
}

sed_in_place_portable() {
  local expr="$1"
  local path="$2"
  local tmp
  tmp="$(mktemp "${path}.sed-XXXXXX")"
  sed "$expr" "$path" >"$tmp"
  mv "$tmp" "$path"
}

read_json_array_len() {
  python3 - "$1" <<'PY'
import json, os, sys
payload = json.loads(os.environ["BEAM_JSON_PAYLOAD"])
value = payload
for part in sys.argv[1].split("."):
    if isinstance(value, list):
        value = value[int(part)]
    else:
        value = value[part]
print(len(value))
PY
}

json_text_field() {
  local payload="$1"
  local field="$2"
  BEAM_JSON_PAYLOAD="$payload" read_json_text_field "$field"
}

json_array_len() {
  local payload="$1"
  local field="$2"
  BEAM_JSON_PAYLOAD="$payload" read_json_array_len "$field"
}

json_file_text_field() {
  local payload_file="$1"
  local field="$2"
  BEAM_JSON_PAYLOAD="$(cat "$payload_file")" read_json_text_field "$field"
}

json_file_array_len() {
  local payload_file="$1"
  local field="$2"
  BEAM_JSON_PAYLOAD="$(cat "$payload_file")" read_json_array_len "$field"
}

beam_wrapper_command_version() {
  local kind="$1"
  shift
  local label="$1"
  shift
  local out
  if ! out="$("$@")"; then
    echo "expected $label $kind to succeed" >&2
    return 1
  fi
  if [ "$(json_text_field "$out" ok)" != "true" ]; then
    echo "expected $label $kind response to be ok=true" >&2
    printf '%s\n' "$out" >&2
    return 1
  fi
  local version
  version="$(json_text_field "$out" result.version)"
  case "$version" in
    ""|*[!0-9]*)
      echo "expected $label $kind response to include numeric result.version" >&2
      printf '%s\n' "$out" >&2
      return 1
      ;;
  esac
  printf '%s\n' "$version"
}

beam_wrapper_sync_version() {
  local label="$1"
  shift
  beam_wrapper_command_version sync "$label" "$@"
}

beam_wrapper_update_version() {
  local label="$1"
  shift
  beam_wrapper_command_version update "$label" "$@"
}

print_json_file_assertion_context() {
  local payload_file="$1"
  local context_file
  shift
  cat "$payload_file" >&2
  for context_file in "$@"; do
    if [ -f "$context_file" ]; then
      cat "$context_file" >&2
    fi
  done
}

print_json_payload_assertion_context() {
  local payload="$1"
  local context_file
  shift
  printf '%s\n' "$payload" >&2
  for context_file in "$@"; do
    if [ -f "$context_file" ]; then
      cat "$context_file" >&2
    fi
  done
}

assert_json_field_equals() {
  local label="$1"
  local payload="$2"
  local field="$3"
  local expected="$4"
  local actual
  shift 4
  actual="$(json_text_field "$payload" "$field")"
  if [ "$actual" != "$expected" ]; then
    echo "expected $label to report $field = $expected, got ${actual:-<empty>}" >&2
    print_json_payload_assertion_context "$payload" "$@"
    exit 1
  fi
}

assert_json_field_bool() {
  local label="$1"
  local payload="$2"
  local field="$3"
  local actual
  shift 3
  actual="$(json_text_field "$payload" "$field")"
  if [ "$actual" != "true" ] && [ "$actual" != "false" ]; then
    echo "expected $label to report boolean $field, got ${actual:-<empty>}" >&2
    print_json_payload_assertion_context "$payload" "$@"
    exit 1
  fi
}

assert_json_field_absent() {
  local label="$1"
  local payload="$2"
  local field="$3"
  shift 3
  if BEAM_JSON_PAYLOAD="$payload" json_text_has_field "$field"; then
    echo "expected $label to omit $field" >&2
    print_json_payload_assertion_context "$payload" "$@"
    exit 1
  fi
}

assert_json_file_field_equals() {
  local label="$1"
  local payload_file="$2"
  local field="$3"
  local expected="$4"
  local actual
  shift 4
  actual="$(json_file_text_field "$payload_file" "$field")"
  if [ "$actual" != "$expected" ]; then
    echo "expected $label to report $field = $expected, got ${actual:-<empty>}" >&2
    print_json_file_assertion_context "$payload_file" "$@"
    exit 1
  fi
}

assert_json_field_nonempty() {
  local label="$1"
  local payload="$2"
  local field="$3"
  local actual
  shift 3
  actual="$(json_text_field "$payload" "$field")"
  if [ -z "$actual" ]; then
    echo "expected $label to report a non-empty $field" >&2
    print_json_payload_assertion_context "$payload" "$@"
    exit 1
  fi
}

assert_json_field_int_ge() {
  local label="$1"
  local payload="$2"
  local field="$3"
  local minimum="$4"
  local actual
  shift 4
  actual="$(json_text_field "$payload" "$field")"
  case "$actual" in
    ""|*[!0-9]*)
      echo "expected $label to report numeric $field >= $minimum, got ${actual:-<empty>}" >&2
      print_json_payload_assertion_context "$payload" "$@"
      exit 1
      ;;
  esac
  if [ "${actual:-0}" -lt "$minimum" ]; then
    echo "expected $label to report $field >= $minimum, got ${actual:-<empty>}" >&2
    print_json_payload_assertion_context "$payload" "$@"
    exit 1
  fi
}

assert_json_completed_file_progress() {
  local label="$1"
  local payload="$2"
  local prefix="$3"
  shift 3
  # Results omit completed progress (docs/SYNC_AND_DIAGNOSTICS.md, "Reporting Surfaces"); when the
  # field is present it must describe completed progress.
  if ! BEAM_JSON_PAYLOAD="$payload" json_text_has_field "$prefix"; then
    return 0
  fi
  assert_json_field_equals "$label" "$payload" "$prefix.done" true "$@"
  assert_json_field_absent "$label" "$payload" "$prefix.rangeStartLine" "$@"
  assert_json_field_absent "$label" "$payload" "$prefix.range_start_line" "$@"
  assert_json_field_absent "$label" "$payload" "$prefix.line" "$@"
  assert_json_field_absent "$label" "$payload" "$prefix.totalLines" "$@"
  assert_json_field_absent "$label" "$payload" "$prefix.total_lines" "$@"
  assert_json_field_absent "$label" "$payload" "$prefix.rangeEndLine" "$@"
  local end_key="$prefix.range_end_line"
  if BEAM_JSON_PAYLOAD="$payload" json_text_has_field "$end_key"; then
    assert_json_field_int_ge "$label" "$payload" "$end_key" 1 "$@"
  fi
}

assert_json_file_field_int_ge() {
  local label="$1"
  local payload_file="$2"
  local field="$3"
  local minimum="$4"
  local actual
  shift 4
  actual="$(json_file_text_field "$payload_file" "$field")"
  case "$actual" in
    ""|*[!0-9]*)
      echo "expected $label to report numeric $field >= $minimum, got ${actual:-<empty>}" >&2
      print_json_file_assertion_context "$payload_file" "$@"
      exit 1
      ;;
  esac
  if [ "${actual:-0}" -lt "$minimum" ]; then
    echo "expected $label to report $field >= $minimum, got ${actual:-<empty>}" >&2
    print_json_file_assertion_context "$payload_file" "$@"
    exit 1
  fi
}

assert_json_file_field_absent() {
  local label="$1"
  local payload_file="$2"
  local field="$3"
  shift 3
  if BEAM_JSON_PAYLOAD="$(cat "$payload_file")" json_text_has_field "$field"; then
    echo "expected $label to omit $field" >&2
    print_json_file_assertion_context "$payload_file" "$@"
    exit 1
  fi
}

assert_json_array_len_equals() {
  local label="$1"
  local payload="$2"
  local field="$3"
  local expected="$4"
  local actual
  shift 4
  actual="$(json_array_len "$payload" "$field")"
  if [ "$actual" != "$expected" ]; then
    echo "expected $label to report $field length = $expected, got ${actual:-<empty>}" >&2
    print_json_payload_assertion_context "$payload" "$@"
    exit 1
  fi
}

assert_json_file_array_len_equals() {
  local label="$1"
  local payload_file="$2"
  local field="$3"
  local expected="$4"
  local actual
  shift 4
  actual="$(json_file_array_len "$payload_file" "$field")"
  if [ "$actual" != "$expected" ]; then
    echo "expected $label to report $field length = $expected, got ${actual:-<empty>}" >&2
    print_json_file_assertion_context "$payload_file" "$@"
    exit 1
  fi
}

expect_file() {
  if [ ! -f "$1" ]; then
    echo "missing expected file: $1" >&2
    exit 1
  fi
}

expect_owned_tmp_dir() {
  beam_test_expect_owned_tmp_dir "$1" beam-wrapper
}

expect_path_within_tmp_dir() {
  beam_test_expect_path_within_owned_tmp_dir "$1" "$2" beam-wrapper
}

remove_owned_tmp_tree() {
  local path="$1"
  beam_test_remove_owned_tmp_tree "$path" beam-wrapper
}

remove_tmp_tree_within() {
  local path="$1"
  local root="$2"
  beam_test_remove_tmp_tree_within_owned_tmp_dir "$path" "$root" beam-wrapper
}

beam_wrapper_expect_file() {
  if [ ! -f "$1" ]; then
    echo "missing expected file: $1" >&2
    exit 1
  fi
}

beam_wrapper_cleanup() {
  local pid root failed=0

  for pid in ${beam_wrapper_managed_pids[@]+"${beam_wrapper_managed_pids[@]}"}; do
    beam_test_reap_owner "$pid" || failed=1
  done

  for root in ${beam_wrapper_managed_roots[@]+"${beam_wrapper_managed_roots[@]}"}; do
    beam_test_stop_session "$beam_script" "$root" || failed=1
  done

  if [ "$failed" -ne 0 ]; then
    echo "fixture teardown failed; retained $beam_wrapper_tmp_root" >&2
    return 1
  fi
  if [ -n "${beam_wrapper_tmp_root:-}" ] && [ -d "$beam_wrapper_tmp_root" ]; then
    beam_test_remove_owned_tmp_tree "$beam_wrapper_tmp_root"
  fi
}

beam_wrapper_init() {
  beam_test_require_tools python3 rsync || return
  beam_wrapper_admit_installation "$1" bin/lean-beam bin/lean-beam-search || return
  search_helper="$BEAM_TEST_INSTALLATION/bin/lean-beam-search"
  beam_test_require_loopback || return
  beam_test_mktemp_dir beam_wrapper_tmp_root beam-wrapper-suite || return
  beam_wrapper_managed_roots=()
  beam_wrapper_managed_pids=()
  beam_wrapper_last_owner_pid=""
  trap beam_wrapper_cleanup EXIT
  beam_test_preflight filesystem "$beam_wrapper_tmp_root" || return
  beam_test_configure_env execution "$beam_wrapper_tmp_root"
}

beam_wrapper_register_root() {
  beam_wrapper_managed_roots+=("$1")
}

beam_wrapper_register_pid() {
  beam_wrapper_managed_pids+=("$1")
}

beam_wrapper_unregister_pid() {
  local target="$1"
  local pid
  local -a kept_pids=()
  for pid in ${beam_wrapper_managed_pids[@]+"${beam_wrapper_managed_pids[@]}"}; do
    if [ "$pid" != "$target" ]; then
      kept_pids+=("$pid")
    fi
  done
  beam_wrapper_managed_pids=(${kept_pids[@]+"${kept_pids[@]}"})
}

beam_wrapper_start_owner() {
  local root="$1"
  local out="$root/.beam/test-owner.out"
  local err="$root/.beam/test-owner.err"
  local registry="$root/.beam/beam-daemon.json"

  "$beam_script" --root "$root" serve >"$out" 2>"$err" &
  beam_wrapper_last_owner_pid="$!"
  beam_wrapper_register_pid "$beam_wrapper_last_owner_pid"
  if ! wait_for_file "$registry" "Beam session owner registry" 60 ||
      ! wait_for_file_text "$err" "serving Beam session" "Beam session owner readiness" 600 0.1; then
    echo "expected explicit Beam session owner to become ready for $root" >&2
    if [ -f "$out" ]; then
      cat "$out" >&2
    fi
    if [ -f "$err" ]; then
      cat "$err" >&2
    fi
    exit 1
  fi
}

beam_wrapper_prepare_project_root() {
  local destination_name="$1"
  local fixture_root="$beam_wrapper_tmp_root/$2"

  mkdir -p "$fixture_root" || return
  rsync -a --exclude='.beam/' --exclude='.lake/' tests/save_olean_project/ "$fixture_root"/ || return
  rm -rf -- "$fixture_root/.beam" || return
  mkdir -p "$fixture_root/.beam" || return
  chmod 700 "$fixture_root/.beam" || return
  beam_wrapper_register_root "$fixture_root"
  printf -v "$destination_name" '%s' "$fixture_root"
}

beam_wrapper_prepare_project_root_with_scenario_docs() {
  local caller_variable="$1" scenario_root
  beam_wrapper_prepare_project_root scenario_root "$2" || return
  mkdir -p "$scenario_root/tests/scenario/docs" || return
  cp tests/scenario/docs/CommandA.lean "$scenario_root/tests/scenario/docs/CommandA.lean" || return
  cp tests/scenario/docs/SlowPoll.lean "$scenario_root/tests/scenario/docs/SlowPoll.lean" || return
  printf -v "$caller_variable" '%s' "$scenario_root"
}

beam_wrapper_mktemp_file() {
  mktemp "$beam_wrapper_tmp_root/$1-XXXXXX"
}

beam_wrapper_registry_path() {
  printf '%s\n' "$1/.beam/beam-daemon.json"
}

# Compare a shell-independent command without parsing a rendered diagnostic.
assert_json_file_command_equals() {
  local label="$1" payload_file="$2" field="$3" executable="$4"
  shift 4
  python3 - "$label" "$payload_file" "$field" "$executable" "$@" <<'PYCOMMAND'
import json
from pathlib import Path
import sys
label, payload, field, executable, *arguments = sys.argv[1:]
value = json.loads(Path(payload).read_text())
for component in field.split("."):
    value = value[component]
expected = {"executable": executable, "arguments": arguments}
assert value == expected, (label, value, expected)
PYCOMMAND
}
