#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Author: Emilio J. Gallego Arias

set -euo pipefail

test_invocation_dir=$PWD
unset CDPATH
cd "$(dirname "$0")/.."
# shellcheck source=tests/lib/beam-wrapper-common.sh
. tests/lib/beam-wrapper-common.sh

beam_wrapper_init "$test_invocation_dir"

beam_wrapper_prepare_project_root broken_root diagnostics-broken
beam_wrapper_prepare_project_root guard_msgs_io_stderr_root diagnostics-guard-msgs-io-stderr
beam_wrapper_prepare_project_root warn_root diagnostics-warn
beam_wrapper_prepare_project_root warn_full_root diagnostics-warn-full
beam_wrapper_prepare_project_root stale_root diagnostics-stale
beam_wrapper_prepare_project_root renamed_stale_root diagnostics-renamed-stale

beam_wrapper_start_owner "$broken_root"
beam_wrapper_start_owner "$guard_msgs_io_stderr_root"
beam_wrapper_start_owner "$warn_root"
beam_wrapper_start_owner "$warn_full_root"
beam_wrapper_start_owner "$stale_root"
beam_wrapper_start_owner "$renamed_stale_root"

fail_json() {
  local message="$1"
  local json_payload="$2"
  local err_file="${3:-}"
  echo "$message" >&2
  printf '%s\n' "$json_payload" >&2
  if [ -n "$err_file" ]; then
    cat "$err_file" >&2
  fi
  exit 1
}

expect_json_field_absent() {
  local json_payload="$1"
  local field="$2"
  local label="$3"
  local err_file="${4:-}"
  if BEAM_JSON_PAYLOAD="$json_payload" json_text_has_field "$field"; then
    fail_json "expected $label to omit $field" "$json_payload" "$err_file"
  fi
}

expect_json_field_present() {
  local json_payload="$1"
  local field="$2"
  local label="$3"
  local err_file="${4:-}"
  if ! BEAM_JSON_PAYLOAD="$json_payload" json_text_has_field "$field"; then
    fail_json "expected $label to include $field" "$json_payload" "$err_file"
  fi
}

expect_json_text_eq() {
  local json_payload="$1"
  local field="$2"
  local expected="$3"
  local label="$4"
  local err_file="${5:-}"
  local actual
  actual="$(BEAM_JSON_PAYLOAD="$json_payload" read_json_text_field "$field")"
  if [ "$actual" != "$expected" ]; then
    fail_json "expected $label $field = $expected, got $actual" "$json_payload" "$err_file"
  fi
}

expect_json_int_at_least() {
  local json_payload="$1"
  local field="$2"
  local minimum="$3"
  local label="$4"
  local err_file="${5:-}"
  local actual
  actual="$(BEAM_JSON_PAYLOAD="$json_payload" read_json_text_field "$field")"
  if [ "$actual" -lt "$minimum" ]; then
    fail_json "expected $label $field >= $minimum, got $actual" "$json_payload" "$err_file"
  fi
}

expect_no_top_level_readiness_fields() {
  local json_payload="$1"
  local prefix="$2"
  local label="$3"
  local err_file="${4:-}"
  expect_json_field_absent "$json_payload" "$prefix.errorCount" "$label sync verdict" "$err_file"
  expect_json_field_absent "$json_payload" "$prefix.warningCount" "$label sync verdict" "$err_file"
  expect_json_field_absent "$json_payload" "$prefix.error_count" "$label sync verdict" "$err_file"
  expect_json_field_absent "$json_payload" "$prefix.warning_count" "$label sync verdict" "$err_file"
  expect_json_field_absent "$json_payload" "$prefix.saveReady" "$label sync verdict" "$err_file"
  expect_json_field_absent "$json_payload" "$prefix.saveReadyReason" "$label sync verdict" "$err_file"
  expect_json_field_absent "$json_payload" "$prefix.save_ready" "$label sync verdict" "$err_file"
  expect_json_field_absent "$json_payload" "$prefix.save_ready_reason" "$label sync verdict" "$err_file"
}

expect_sync_result_shape() {
  local json_payload="$1"
  local prefix="$2"
  local label="$3"
  local err_file="${4:-}"
  expect_json_text_eq "$json_payload" "$prefix.path" "SaveSmoke/B.lean" "$label sync path" "$err_file"
  # `diagnostics.counts` is omitted when every count is zero; callers assert the counts they expect.
  expect_json_field_present "$json_payload" "$prefix.readiness" "$label readiness" "$err_file"
}

echo "[beam-wrapper:diagnostics] starting blocking-error diagnostics"
(
  cd "$broken_root"

  printf 'def bVal : Nat := "broken"\n' > SaveSmoke/B.lean
  broken_sync_json="$(beam_wrapper_mktemp_file broken-sync-json)"
  broken_sync_err="$(beam_wrapper_mktemp_file broken-sync-err)"
  "$beam_script" sync SaveSmoke/B.lean >"$broken_sync_json" 2>"$broken_sync_err"
  broken_sync="$(cat "$broken_sync_json")"
  if [ "$(BEAM_JSON_PAYLOAD="$broken_sync" read_json_text_field ok)" != "true" ]; then
    echo "expected sync to succeed even when Lean reports diagnostics" >&2
    printf '%s\n' "$broken_sync" >&2
    cat "$broken_sync_err" >&2
    exit 1
  fi
  assert_json_completed_file_progress "broken sync" "$broken_sync" result.document_progress "$broken_sync_err"
  expect_sync_result_shape "$broken_sync" result "broken sync" "$broken_sync_err"
  expect_no_top_level_readiness_fields "$broken_sync" result "broken sync" "$broken_sync_err"
  # Zero counts and empty fields are omitted from CLI results.
  assert_json_field_absent "broken sync diagnostic counts" "$broken_sync" \
    result.diagnostics.counts.warning "$broken_sync_err"
  expect_json_text_eq "$broken_sync" result.readiness.save_ready false \
    "broken sync readiness" "$broken_sync_err"
  expect_json_int_at_least "$broken_sync" result.readiness.blocking_error_count 1 \
    "broken sync readiness" "$broken_sync_err"
  expect_json_text_eq "$broken_sync" result.readiness.reason documentErrors \
    "broken sync readiness" "$broken_sync_err"
  expect_json_field_absent "$broken_sync" result.diagnostics.items "broken sync final json" "$broken_sync_err"
  if ! grep -Eq '^beam: diagnostic error SaveSmoke/B\.lean:[0-9]+:[0-9]+: ' "$broken_sync_err"; then
    echo "expected broken sync to stream an error diagnostic on stderr" >&2
    printf '%s\n' "$broken_sync" >&2
    cat "$broken_sync_err" >&2
    exit 1
  fi

  broken_resync_json="$(beam_wrapper_mktemp_file broken-resync-json)"
  broken_resync_err="$(beam_wrapper_mktemp_file broken-resync-err)"
  "$beam_script" sync SaveSmoke/B.lean >"$broken_resync_json" 2>"$broken_resync_err"
  broken_resync="$(cat "$broken_resync_json")"
  if [ "$(BEAM_JSON_PAYLOAD="$broken_resync" read_json_text_field ok)" != "true" ]; then
    echo "expected unchanged broken sync to succeed even when Lean reports diagnostics" >&2
    printf '%s\n' "$broken_resync" >&2
    cat "$broken_resync_err" >&2
    exit 1
  fi
  expect_no_top_level_readiness_fields "$broken_resync" result "unchanged broken sync" "$broken_resync_err"
  expect_json_int_at_least "$broken_resync" result.readiness.blocking_error_count 1 \
    "unchanged broken sync readiness" "$broken_resync_err"

  close_save_json="$(beam_wrapper_mktemp_file close-save-json)"
  close_save_err="$(beam_wrapper_mktemp_file close-save-err)"
  if "$beam_script" close-save SaveSmoke/B.lean >"$close_save_json" 2>"$close_save_err"; then
    echo "expected close-save to fail on a file with Lean errors" >&2
    cat "$close_save_json" >&2
    cat "$close_save_err" >&2
    exit 1
  fi
  close_save_failed="$(cat "$close_save_json")"
  if [ "$(BEAM_JSON_PAYLOAD="$close_save_failed" read_json_text_field error.data.sync.readiness.save_ready)" != "false" ]; then
    echo "expected failed close-save to include blocking sync verdict" >&2
    cat "$close_save_json" >&2
    cat "$close_save_err" >&2
    exit 1
  fi
  if [ "$(BEAM_JSON_PAYLOAD="$close_save_failed" read_json_text_field error.data.sync.readiness.blocking_error_count)" -lt 1 ]; then
    echo "expected failed close-save sync verdict to report save-blocking errors" >&2
    cat "$close_save_json" >&2
    cat "$close_save_err" >&2
    exit 1
  fi
  expect_json_text_eq "$close_save_failed" error.data.sync.path SaveSmoke/B.lean \
    "failed close-save sync path" "$close_save_err"
  close_out="$("$beam_script" close SaveSmoke/B.lean)"
  if [ "$(BEAM_JSON_PAYLOAD="$close_out" read_json_text_field ok)" != "true" ]; then
    echo "expected plain close to succeed after a broken speculative session" >&2
    printf '%s\n' "$close_out" >&2
    exit 1
  fi

  stats_out="$("$beam_script" stats)"
  if [ "$(BEAM_JSON_PAYLOAD="$stats_out" read_json_text_field result.session.open_doc_count)" != "0" ]; then
    echo "expected final close to leave zero open Beam daemon documents" >&2
    printf '%s\n' "$stats_out" >&2
    exit 1
  fi
)
echo "[beam-wrapper:diagnostics] passed: blocking-error diagnostics"

echo "[beam-wrapper:diagnostics] starting guard_msgs stderr handling"
(
  cd "$guard_msgs_io_stderr_root"

  cat > SaveSmoke/B.lean <<'EOF'
/--
info: stderr from IO.eprintln
---
info: true
-/
#guard_msgs in
#eval do
  IO.eprintln "stderr from IO.eprintln"
  pure true
EOF

  guard_sync_json="$(beam_wrapper_mktemp_file guard-msgs-io-stderr-sync-json)"
  guard_sync_err="$(beam_wrapper_mktemp_file guard-msgs-io-stderr-sync-err)"
  "$beam_script" sync SaveSmoke/B.lean +all-diagnostics >"$guard_sync_json" 2>"$guard_sync_err"
  guard_sync="$(cat "$guard_sync_json")"
  if [ "$(BEAM_JSON_PAYLOAD="$guard_sync" read_json_text_field ok)" != "true" ]; then
    echo "expected IO.eprintln guard_msgs sync to succeed" >&2
    printf '%s\n' "$guard_sync" >&2
    cat "$guard_sync_err" >&2
    exit 1
  fi
  assert_json_completed_file_progress "IO.eprintln guard_msgs sync" "$guard_sync" result.document_progress \
    "$guard_sync_err"
  expect_sync_result_shape "$guard_sync" result "IO.eprintln guard_msgs sync" \
    "$guard_sync_err"
  expect_json_text_eq "$guard_sync" result.readiness.save_ready true \
    "IO.eprintln guard_msgs sync readiness" "$guard_sync_err"
  assert_json_field_absent "IO.eprintln guard_msgs sync readiness" "$guard_sync" \
    result.readiness.blocking_error_count "$guard_sync_err"
  assert_json_field_absent "IO.eprintln guard_msgs sync diagnostic counts" "$guard_sync" \
    result.diagnostics.counts "$guard_sync_err"
  if grep -Fq "Docstring on \`#guard_msgs\` does not match generated message" "$guard_sync_err"; then
    echo "expected IO.eprintln guard_msgs sync to accept stderr output as a generated message" >&2
    printf '%s\n' "$guard_sync" >&2
    cat "$guard_sync_err" >&2
    exit 1
  fi
)
echo "[beam-wrapper:diagnostics] passed: guard_msgs stderr handling"

echo "[beam-wrapper:diagnostics] starting default warning filtering"
(
  cd "$warn_root"
  "$beam_script" stats > /dev/null

  cat > SaveSmoke/B.lean <<'EOF'
def bVal : Nat := 1

set_option linter.unusedVariables true in
theorem warnOnly (n : Nat) : True := by
  trivial
EOF

  warn_sync_json="$(beam_wrapper_mktemp_file warn-sync-json)"
  warn_sync_err="$(beam_wrapper_mktemp_file warn-sync-err)"
  "$beam_script" sync SaveSmoke/B.lean >"$warn_sync_json" 2>"$warn_sync_err"
  warn_sync="$(cat "$warn_sync_json")"
  if [ "$(BEAM_JSON_PAYLOAD="$warn_sync" read_json_text_field ok)" != "true" ]; then
    echo "expected warning-only sync to succeed" >&2
    printf '%s\n' "$warn_sync" >&2
    cat "$warn_sync_err" >&2
    exit 1
  fi
  assert_json_completed_file_progress "warning-only sync" "$warn_sync" result.document_progress \
    "$warn_sync_err"
  expect_no_top_level_readiness_fields "$warn_sync" result "warning-only sync" "$warn_sync_err"
  expect_json_int_at_least "$warn_sync" result.diagnostics.counts.warning 1 \
    "warning-only sync diagnostic counts" "$warn_sync_err"
  expect_json_field_absent "$warn_sync" result.diagnostics.items "warning-only sync final json" "$warn_sync_err"
  if grep -Eq '^beam: diagnostic warning SaveSmoke/B\.lean:[0-9]+:[0-9]+: ' "$warn_sync_err"; then
    echo "expected warning-only sync without +all-diagnostics to suppress warning diagnostics" >&2
    printf '%s\n' "$warn_sync" >&2
    cat "$warn_sync_err" >&2
    exit 1
  fi

  warn_save_json="$(beam_wrapper_mktemp_file warn-save-json)"
  warn_save_err="$(beam_wrapper_mktemp_file warn-save-err)"
  "$beam_script" save SaveSmoke/B.lean >"$warn_save_json" 2>"$warn_save_err"
  warn_save="$(cat "$warn_save_json")"
  if [ "$(BEAM_JSON_PAYLOAD="$warn_save" read_json_text_field ok)" != "true" ]; then
    echo "expected warning-only save to succeed" >&2
    printf '%s\n' "$warn_save" >&2
    cat "$warn_save_err" >&2
    exit 1
  fi
  assert_json_completed_file_progress "warning-only save" "$warn_save" result.document_progress \
    "$warn_save_err"
  expect_no_top_level_readiness_fields "$warn_save" result.sync "warning-only save" "$warn_save_err"
  expect_json_int_at_least "$warn_save" result.sync.diagnostics.counts.warning 1 \
    "warning-only save diagnostic counts" "$warn_save_err"
  expect_sync_result_shape "$warn_save" result.sync "warning-only save" "$warn_save_err"
  expect_json_text_eq "$warn_save" result.sync.readiness.save_ready true \
    "warning-only save readiness" "$warn_save_err"
  if grep -Eq '^beam: diagnostic warning SaveSmoke/B\.lean:[0-9]+:[0-9]+: ' "$warn_save_err"; then
    echo "expected warning-only save without +all-diagnostics to suppress warning diagnostics" >&2
    printf '%s\n' "$warn_save" >&2
    cat "$warn_save_err" >&2
    exit 1
  fi
)
echo "[beam-wrapper:diagnostics] passed: default warning filtering"

echo "[beam-wrapper:diagnostics] starting full warning streaming"
(
  cd "$warn_full_root"
  "$beam_script" stats > /dev/null

  cat > SaveSmoke/B.lean <<'EOF'
def bVal : Nat := 1

set_option linter.unusedVariables true in
theorem warnOnly (n : Nat) : True := by
  trivial
EOF

  warn_sync_full_json="$(beam_wrapper_mktemp_file warn-sync-full-json)"
  warn_sync_full_err="$(beam_wrapper_mktemp_file warn-sync-full-err)"
  "$beam_script" sync SaveSmoke/B.lean +all-diagnostics >"$warn_sync_full_json" 2>"$warn_sync_full_err"
  warn_sync_full="$(cat "$warn_sync_full_json")"
  if [ "$(BEAM_JSON_PAYLOAD="$warn_sync_full" read_json_text_field ok)" != "true" ]; then
    echo "expected warning-only sync +all-diagnostics to succeed" >&2
    printf '%s\n' "$warn_sync_full" >&2
    cat "$warn_sync_full_err" >&2
    exit 1
  fi
  assert_json_completed_file_progress "warning-only sync +all-diagnostics" "$warn_sync_full" \
    result.document_progress "$warn_sync_full_err"
  expect_no_top_level_readiness_fields "$warn_sync_full" result "warning-only sync +all-diagnostics" "$warn_sync_full_err"
  expect_json_int_at_least "$warn_sync_full" result.diagnostics.counts.warning 1 \
    "warning-only sync +all-diagnostics diagnostic counts" "$warn_sync_full_err"
  expect_json_field_absent "$warn_sync_full" result.diagnostics.items \
    "warning-only sync +all-diagnostics final json" "$warn_sync_full_err"
  warn_count="$(grep -Ec '^beam: diagnostic warning SaveSmoke/B\.lean:[0-9]+:[0-9]+: ' "$warn_sync_full_err" || true)"
  if [ "$warn_count" -eq 0 ]; then
    echo "expected warning-only sync +all-diagnostics to stream warning diagnostics" >&2
    printf '%s\n' "$warn_sync_full" >&2
    cat "$warn_sync_full_err" >&2
    exit 1
  fi

  cat > SaveSmoke/B.lean <<'EOF'
def bVal : Nat := 1

set_option linter.unusedVariables true in
theorem warnOnly (n : Nat) : True := by
  trivial

-- close-save fresh version
EOF

  cat > SaveSmoke/B.lean <<'EOF'
def bVal : Nat := 1

set_option linter.unusedVariables true in
theorem warnOnly (n : Nat) : True := by
  trivial

EOF

  warn_close_save_json="$(beam_wrapper_mktemp_file warn-close-save-json)"
  warn_close_save_err="$(beam_wrapper_mktemp_file warn-close-save-err)"
  "$beam_script" close-save SaveSmoke/B.lean +all-diagnostics >"$warn_close_save_json" 2>"$warn_close_save_err"
  warn_close_save="$(cat "$warn_close_save_json")"
  if [ "$(BEAM_JSON_PAYLOAD="$warn_close_save" read_json_text_field ok)" != "true" ]; then
    echo "expected warning-only close-save +all-diagnostics to succeed" >&2
    printf '%s\n' "$warn_close_save" >&2
    cat "$warn_close_save_err" >&2
    exit 1
  fi
  assert_json_completed_file_progress "warning-only close-save +all-diagnostics" "$warn_close_save" \
    result.document_progress "$warn_close_save_err"
  expect_no_top_level_readiness_fields "$warn_close_save" result.saved.sync \
    "warning-only close-save" "$warn_close_save_err"
  expect_json_int_at_least "$warn_close_save" \
    result.saved.sync.diagnostics.counts.warning 1 \
    "warning-only close-save diagnostic counts" "$warn_close_save_err"
  expect_sync_result_shape "$warn_close_save" result.saved.sync \
    "warning-only close-save" "$warn_close_save_err"
  expect_json_text_eq "$warn_close_save" result.saved.sync.readiness.save_ready true \
    "warning-only close-save readiness" "$warn_close_save_err"
  warn_close_count="$(grep -Ec '^beam: diagnostic warning SaveSmoke/B\.lean:[0-9]+:[0-9]+: ' "$warn_close_save_err" || true)"
  if [ "$warn_close_count" -eq 0 ]; then
    echo "expected warning-only close-save +all-diagnostics to stream warning diagnostics" >&2
    printf '%s\n' "$warn_close_save" >&2
    cat "$warn_close_save_err" >&2
    exit 1
  fi
)
echo "[beam-wrapper:diagnostics] passed: full warning streaming"


echo "[beam-wrapper:diagnostics] starting renamed-dependency stale recovery"
(
  cd "$renamed_stale_root"

  cat > SaveSmoke/B.lean <<'EOF'
def old : Nat := 1
EOF
  cat > SaveSmoke/A.lean <<'EOF'
import SaveSmoke.B

def aVal : Nat := old
EOF

  lake build SaveSmoke/A.lean > /dev/null

  renamed_initial_dep_sync_json="$(beam_wrapper_mktemp_file renamed-initial-dep-sync-json)"
  renamed_initial_dep_sync_err="$(beam_wrapper_mktemp_file renamed-initial-dep-sync-err)"
  "$beam_script" sync SaveSmoke/B.lean >"$renamed_initial_dep_sync_json" 2>"$renamed_initial_dep_sync_err"
  renamed_initial_dep_sync="$(cat "$renamed_initial_dep_sync_json")"
  if [ "$(BEAM_JSON_PAYLOAD="$renamed_initial_dep_sync" read_json_text_field ok)" != "true" ]; then
    echo "expected initial renamed dependency sync to succeed" >&2
    cat "$renamed_initial_dep_sync_json" >&2
    cat "$renamed_initial_dep_sync_err" >&2
    exit 1
  fi

  renamed_initial_sync_json="$(beam_wrapper_mktemp_file renamed-initial-sync-json)"
  renamed_initial_sync_err="$(beam_wrapper_mktemp_file renamed-initial-sync-err)"
  "$beam_script" sync SaveSmoke/A.lean >"$renamed_initial_sync_json" 2>"$renamed_initial_sync_err"
  renamed_initial_sync="$(cat "$renamed_initial_sync_json")"
  if [ "$(BEAM_JSON_PAYLOAD="$renamed_initial_sync" read_json_text_field ok)" != "true" ]; then
    echo "expected initial renamed-importer sync to succeed" >&2
    cat "$renamed_initial_sync_json" >&2
    cat "$renamed_initial_sync_err" >&2
    exit 1
  fi

  cat > SaveSmoke/B.lean <<'EOF'
def old : Nat := 2
EOF

  renamed_presave_dep_sync="$("$beam_script" sync SaveSmoke/B.lean)"
  if [ "$(BEAM_JSON_PAYLOAD="$renamed_presave_dep_sync" read_json_text_field ok)" != "true" ]; then
    echo "expected pre-save stale dependency sync to succeed" >&2
    printf '%s\n' "$renamed_presave_dep_sync" >&2
    exit 1
  fi

  renamed_presave_stale_json="$(beam_wrapper_mktemp_file renamed-presave-stale-json)"
  renamed_presave_stale_err="$(beam_wrapper_mktemp_file renamed-presave-stale-err)"
  if "$beam_script" sync SaveSmoke/A.lean >"$renamed_presave_stale_json" 2>"$renamed_presave_stale_err"; then
    echo "expected importer sync to fail after unsaved dependency change" >&2
    cat "$renamed_presave_stale_json" >&2
    cat "$renamed_presave_stale_err" >&2
    exit 1
  fi
  if [ "$(BEAM_JSON_PAYLOAD="$(cat "$renamed_presave_stale_json")" read_json_text_field error.code)" != "syncBarrierIncomplete" ]; then
    echo "expected pre-save stale failure to expose syncBarrierIncomplete" >&2
    cat "$renamed_presave_stale_json" >&2
    cat "$renamed_presave_stale_err" >&2
    exit 1
  fi
  if [ "$(BEAM_JSON_PAYLOAD="$(cat "$renamed_presave_stale_json")" read_json_text_field error.data.target_path)" != "SaveSmoke/A.lean" ]; then
    echo "expected pre-save stale failure to name its target path" >&2
    cat "$renamed_presave_stale_json" >&2
    cat "$renamed_presave_stale_err" >&2
    exit 1
  fi
  if [ "$(BEAM_JSON_PAYLOAD="$(cat "$renamed_presave_stale_json")" read_json_text_field error.data.stale_direct_deps.0.path)" != "SaveSmoke/B.lean" ]; then
    echo "expected pre-save stale hint to name the direct dependency path" >&2
    cat "$renamed_presave_stale_json" >&2
    cat "$renamed_presave_stale_err" >&2
    exit 1
  fi
  if [ "$(BEAM_JSON_PAYLOAD="$(cat "$renamed_presave_stale_json")" read_json_text_field error.data.stale_direct_deps.0.needs_save)" != "true" ]; then
    echo "expected pre-save stale hint to mark the dependency as needing save" >&2
    cat "$renamed_presave_stale_json" >&2
    cat "$renamed_presave_stale_err" >&2
    exit 1
  fi
  if [ "$(BEAM_JSON_PAYLOAD="$(cat "$renamed_presave_stale_json")" read_json_text_field error.data.save_deps.0)" != "SaveSmoke/B.lean" ]; then
    echo "expected pre-save stale hint to recommend saving the dependency" >&2
    cat "$renamed_presave_stale_json" >&2
    cat "$renamed_presave_stale_err" >&2
    exit 1
  fi
  if [ "$(BEAM_JSON_PAYLOAD="$(cat "$renamed_presave_stale_json")" read_json_text_field error.data.recovery_plan.0)" != "lean-beam save \"SaveSmoke/B.lean\"" ]; then
    echo "expected pre-save stale recovery to expose the dependency save command first" >&2
    cat "$renamed_presave_stale_json" >&2
    cat "$renamed_presave_stale_err" >&2
    exit 1
  fi
  if [ "$(BEAM_JSON_PAYLOAD="$(cat "$renamed_presave_stale_json")" read_json_text_field error.data.recovery_plan.1)" != "lean-beam refresh \"SaveSmoke/A.lean\"" ]; then
    echo "expected pre-save stale recovery to expose importer refresh command after save" >&2
    cat "$renamed_presave_stale_json" >&2
    cat "$renamed_presave_stale_err" >&2
    exit 1
  fi
  expect_json_field_absent "$(cat "$renamed_presave_stale_json")" \
    error.data.recovery_plan.2 "pre-save recovery must end after refresh" "$renamed_presave_stale_err"

  renamed_presave_dep_save="$("$beam_script" save SaveSmoke/B.lean)"
  if [ "$(BEAM_JSON_PAYLOAD="$renamed_presave_dep_save" read_json_text_field ok)" != "true" ]; then
    echo "expected pre-save stale dependency save to succeed" >&2
    printf '%s\n' "$renamed_presave_dep_save" >&2
    exit 1
  fi
  renamed_presave_refreshed_a="$("$beam_script" refresh SaveSmoke/A.lean)"
  if [ "$(BEAM_JSON_PAYLOAD="$renamed_presave_refreshed_a" read_json_text_field ok)" != "true" ]; then
    echo "expected refresh to recover the importer after saving the pre-save dependency" >&2
    printf '%s\n' "$renamed_presave_refreshed_a" >&2
    exit 1
  fi

  cat > SaveSmoke/B.lean <<'EOF'
def new : Nat := 2
EOF
  cat > SaveSmoke/A.lean <<'EOF'
import SaveSmoke.B

def aVal : Nat := new
EOF

  renamed_dep_sync="$("$beam_script" sync SaveSmoke/B.lean)"
  if [ "$(BEAM_JSON_PAYLOAD="$renamed_dep_sync" read_json_text_field ok)" != "true" ]; then
    echo "expected renamed dependency sync to succeed" >&2
    printf '%s\n' "$renamed_dep_sync" >&2
    exit 1
  fi
  renamed_dep_save="$("$beam_script" save SaveSmoke/B.lean)"
  if [ "$(BEAM_JSON_PAYLOAD="$renamed_dep_save" read_json_text_field ok)" != "true" ]; then
    echo "expected renamed dependency save to succeed" >&2
    printf '%s\n' "$renamed_dep_save" >&2
    exit 1
  fi
  lake build SaveSmoke/A.lean > /dev/null

  # The dependency was already saved by Beam, so sync refreshes the importer once by itself.
  renamed_auto_err="$(beam_wrapper_mktemp_file renamed-auto-refresh-err)"
  renamed_auto_sync="$("$beam_script" sync SaveSmoke/A.lean 2>"$renamed_auto_err")"
  assert_json_field_equals "renamed importer auto-refresh" "$renamed_auto_sync" ok true
  assert_json_field_equals "renamed importer auto-refresh" "$renamed_auto_sync" result.refreshed true
  assert_json_field_equals "renamed importer auto-refresh" "$renamed_auto_sync" result.readiness.save_ready true
  renamed_refreshed_a="$("$beam_script" refresh SaveSmoke/A.lean)"
  if [ "$(BEAM_JSON_PAYLOAD="$renamed_refreshed_a" read_json_text_field ok)" != "true" ]; then
    echo "expected refresh to recover the renamed stale importer" >&2
    printf '%s\n' "$renamed_refreshed_a" >&2
    exit 1
  fi
  if [ "$(BEAM_JSON_PAYLOAD="$renamed_refreshed_a" read_json_text_field result.readiness.save_ready)" != "true" ]; then
    echo "expected recovered renamed refresh to report save_ready = true" >&2
    printf '%s\n' "$renamed_refreshed_a" >&2
    exit 1
  fi
)
echo "[beam-wrapper:diagnostics] passed: renamed-dependency stale recovery"

echo "[beam-wrapper:diagnostics] starting stale-import recovery"
(
  cd "$stale_root"
  lake build SaveSmoke/A.lean > /dev/null
  "$beam_script" stats > /dev/null
  printf 'def bVal : Nat := "broken"\n' > SaveSmoke/B.lean

  stale_sync_json="$(beam_wrapper_mktemp_file stale-sync-json)"
  stale_sync_err="$(beam_wrapper_mktemp_file stale-sync-err)"
  if "$beam_script" sync SaveSmoke/A.lean >"$stale_sync_json" 2>"$stale_sync_err"; then
    echo "expected sync to fail when an imported target is stale and rebuild cannot complete" >&2
    cat "$stale_sync_json" >&2
    cat "$stale_sync_err" >&2
    exit 1
  fi
  if ! grep -q 'Lean diagnostics barrier did not complete' "$stale_sync_err"; then
    echo "expected stale-import sync failure to explain the incomplete diagnostics barrier" >&2
    cat "$stale_sync_json" >&2
    cat "$stale_sync_err" >&2
    exit 1
  fi
  if ! grep -q 'sync request returned an error (syncBarrierIncomplete)' "$stale_sync_err"; then
    echo "expected stale-import sync failure to distinguish request failure from ordinary sync diagnostics" >&2
    cat "$stale_sync_json" >&2
    cat "$stale_sync_err" >&2
    exit 1
  fi
  if [ "$(BEAM_JSON_PAYLOAD="$(cat "$stale_sync_json")" read_json_text_field error.code)" != "syncBarrierIncomplete" ]; then
    echo "expected stale-import sync failure to expose syncBarrierIncomplete" >&2
    cat "$stale_sync_json" >&2
    cat "$stale_sync_err" >&2
    exit 1
  fi
  if grep -q 'Beam daemon connection closed' "$stale_sync_err"; then
    echo "expected stale-import sync failure to stay structured instead of reporting a dropped daemon connection" >&2
    cat "$stale_sync_json" >&2
    cat "$stale_sync_err" >&2
    exit 1
  fi
  expect_json_text_eq "$(cat "$stale_sync_json")" error.data.recovery_plan.0 \
    'lean-beam refresh "SaveSmoke/A.lean"' "stale recovery" "$stale_sync_err"
  expect_json_field_absent "$(cat "$stale_sync_json")" \
    error.data.recovery_plan.1 "stale recovery must end after refresh" "$stale_sync_err"

  stale_save_err="$(beam_wrapper_mktemp_file stale-save)"
  if "$beam_script" save SaveSmoke/A.lean >"$stale_save_err" 2>"$stale_save_err.stderr"; then
    echo "expected save to reject an importer whose sync barrier cannot complete" >&2
    cat "$stale_save_err" >&2
    exit 1
  fi
  if ! grep -q 'Lean diagnostics barrier did not complete' "$stale_save_err"; then
    echo "expected stale-import save failure to explain the incomplete diagnostics barrier" >&2
    cat "$stale_save_err" >&2
    exit 1
  fi
  if [ "$(json_file_text_field "$stale_save_err" error.code)" != "syncBarrierIncomplete" ]; then
    echo "expected stale-import save failure to expose syncBarrierIncomplete" >&2
    cat "$stale_save_err" >&2
    exit 1
  fi
  if grep -q 'Beam daemon connection closed' "$stale_save_err"; then
    echo "expected stale-import save failure to stay structured instead of reporting a dropped daemon connection" >&2
    cat "$stale_save_err" >&2
    exit 1
  fi

  printf 'def bVal : Nat := 2\n' > SaveSmoke/B.lean
  recovered_b_sync="$("$beam_script" sync SaveSmoke/B.lean)"
  if [ "$(BEAM_JSON_PAYLOAD="$recovered_b_sync" read_json_text_field ok)" != "true" ]; then
    echo "expected sync on the recovered dependency to succeed" >&2
    printf '%s\n' "$recovered_b_sync" >&2
    exit 1
  fi
  recovered_b_save="$("$beam_script" save SaveSmoke/B.lean)"
  if [ "$(BEAM_JSON_PAYLOAD="$recovered_b_save" read_json_text_field ok)" != "true" ]; then
    echo "expected save on the recovered dependency to succeed" >&2
    printf '%s\n' "$recovered_b_save" >&2
    exit 1
  fi

  # B is saved, so syncing the stale importer refreshes it once and reports that it did.
  auto_refreshed_a="$("$beam_script" sync SaveSmoke/A.lean)"
  assert_json_field_equals "stale importer auto-refresh" "$auto_refreshed_a" ok true
  assert_json_field_equals "stale importer auto-refresh" "$auto_refreshed_a" result.refreshed true
  assert_json_field_equals "stale importer auto-refresh" "$auto_refreshed_a" result.readiness.save_ready true
  assert_json_completed_file_progress "stale importer auto-refresh" "$auto_refreshed_a" result.document_progress


  refreshed_a="$("$beam_script" refresh SaveSmoke/A.lean)"
  if [ "$(BEAM_JSON_PAYLOAD="$refreshed_a" read_json_text_field ok)" != "true" ]; then
    echo "expected refresh to recover a stale target after saving the dependency" >&2
    printf '%s\n' "$refreshed_a" >&2
    exit 1
  fi
  if [ "$(BEAM_JSON_PAYLOAD="$refreshed_a" read_json_text_field result.readiness.save_ready)" != "true" ]; then
    echo "expected recovered refresh to report save_ready = true" >&2
    printf '%s\n' "$refreshed_a" >&2
    exit 1
  fi
  assert_json_completed_file_progress "recovered refresh" "$refreshed_a" result.document_progress
)
echo "[beam-wrapper:diagnostics] passed: stale-import recovery"
