#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Author: Emilio J. Gallego Arias

set -euo pipefail

unset CDPATH
cd "$(dirname "$0")/.."
# shellcheck source=tests/lib/ci-steps.sh
. tests/lib/ci-steps.sh
# shellcheck source=tests/lib/test-env.sh
. tests/lib/test-env.sh
beam_test_configure_env construction
BEAM_TEST_SUITE="${BEAM_TEST_SUITE:-beam-fast}"

beam_fast_state_root="$(mktemp -d /tmp/beam-fast-state-XXXXXX)"
# Match the physical paths reported by installed launchers, including macOS /private/var aliases.
beam_fast_state_root="$(cd "$beam_fast_state_root" && pwd -P)"
beam_fast_retain_state=false
beam_fast_cleanup() {
  if [ "$beam_fast_retain_state" = true ]; then
    printf 'retained fast-suite workspace with save-finalization evidence: %s\n' "$beam_fast_state_root" >&2
    return 0
  fi
  rm -rf -- "$beam_fast_state_root"
}
trap beam_fast_cleanup EXIT
beam_test_configure_env construction "$beam_fast_state_root"

run_step "daemon safety checks" bash scripts/check-daemon-safety.sh
run_step "task priority checks" bash scripts/check-task-priority.sh
run_step "runtime boundary" python3 tests/test-runtime-boundary.py
run_step "Markdown links" bash scripts/check-markdown-links.sh
run_step "skill budget" python3 tests/test-skill-budget.py
run_quiet_step "toolchain registry validation" python3 scripts/ci-toolchains.py
run_step "toolchain CI matrix" python3 tests/test-toolchain-ci-matrix.py
run_step "macOS profile selection" python3 tests/test-ci-macos.py
run_step "macOS platform driver" python3 tests/test-macos-platform-driver.py
run_step "toolchain registry" python3 tests/test-toolchain-registry.py
run_step "toolchain compatibility owner" python3 tests/test-toolchain-compat-owner.py
run_step "installed MCP smoke harness" python3 tests/test-installed-mcp-smoke.py
# This comparison runner already executes the Lean pure selection below.
run_step "Python unit tests" env PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 +  uv run --frozen python -m pytest -c pyproject.toml -m unit -q
run_step "pipe line framing" python3 tests/test-pipe-lines.py
run_step "project SDK binding" python3 tests/test-project-sdk.py
run_step "fixture workspace evidence" python3 tests/test-fixture-workspace.py
run_step "extended CI helper" python3 tests/test-extended-ci.py
run_step "process watchdog" python3 tests/test-process-watchdog.py
run_step "PID receipt sharing" python3 tests/test-pid-receipts.py
run_step "CI step logging" python3 tests/test-ci-steps.py

run_quiet_step "defensive validation Git isolation" bash tests/test-validate-defensive.sh
beam_test_require_loopback

run_quiet_step "build runtime and fixtures" lake build \
  Beam.LSP:shared \
  BeamPrivateSaveGate:shared \
  beam-cli \
  beam-daemon \
  beam-daemon-fixture \
  beam-lake-helper-client-fixture \
  lean-beam-mcp \
  beam-system-contract-test \
  beam-transaction-test \
  beam-prune-lock-test \
  beam-fast-test \
  beam-backend-process-test \
  beam-transport-test \
  beam-broker-protocol-test \
  beam-broker-pending-test \
  beam-broker-document-state-test \
  beam-closing-model-test \
  beam-publication-test \
  beam-broker-open-docs-test \
  beam-daemon-smoke-test \
  beam-sync-concurrency-test \
  beam-daemon-save-stream-test \
  beam-daemon-stream-contract-test \
  beam-sync-result-test \
  beam-daemon-backend-startup-test \
  beam-cli-daemon-test \
  beam-feedback-test \
  beam-mcp-render-test \
  beam-mcp-projection-test \
  beam-installation-construction-test \
  beam-installation-manifest-test \
  beam-installation-lookup-test \
  beam-installation-stage-fixture \
  beam-mcp-protocol-test

beam_test_configure_env execution "$beam_fast_state_root"
run_step "Lean pure cases" python3 tests/lib/process_watchdog.py \
  --timeout 30 -- env LEAN_ABORT_ON_PANIC=1 \
  .lake/build/bin/beam-fast-test --suite pure
run_step "Lean runtime cases" python3 tests/lib/process_watchdog.py \
  --timeout 60 -- env LEAN_ABORT_ON_PANIC=1 \
  .lake/build/bin/beam-fast-test --suite runtime
export BEAM_SESSION_ROOT="$beam_fast_state_root/sessions"
export BEAM_TEST_INSTALLATION="$beam_fast_state_root/installation"
export BEAM_TEST_PROJECT="$beam_fast_state_root/project"
run_quiet_step "stage installed test runtime" python3 tests/installation_fixture.py \
  "$BEAM_TEST_INSTALLATION" --project "$BEAM_TEST_PROJECT"
run_step "session remedy invocations" python3 tests/test-session-remedies.py
installed_contracts=(env PYTHONPATH="$PWD/tests" python3 -S -m beam_test.installed_contracts)
run_step "filesystem-root project discovery" "${installed_contracts[@]}" root-discovery "$BEAM_TEST_INSTALLATION"

run_quiet_step "CLI error boundary" python3 tests/test-cli-errors.py
run_quiet_step "partial-setup doctor" python3 tests/test-beam-doctor.py
run_quiet_step "client configuration doctor" python3 tests/test-client-doctor.py
run_quiet_step "native client configuration doctor" python3 tests/test-client-doctor-native.py
run_quiet_step system-contracts python3 tests/test-system-contracts.py
run_quiet_step transaction python3 tests/lib/process_watchdog.py \
  --timeout 30 -- .lake/build/bin/beam-transaction-test
run_quiet_step prune-lock python3 tests/lib/process_watchdog.py \
  --timeout 30 -- .lake/build/bin/beam-prune-lock-test
run_quiet_step backend-process .lake/build/bin/beam-backend-process-test
run_quiet_step broker-transport python3 tests/lib/process_watchdog.py \
  --timeout 30 -- .lake/build/bin/beam-transport-test
run_quiet_step broker-protocol .lake/build/bin/beam-broker-protocol-test
run_quiet_step broker-pending .lake/build/bin/beam-broker-pending-test
run_quiet_step broker-document-state .lake/build/bin/beam-broker-document-state-test
run_quiet_step closing-model .lake/build/bin/beam-closing-model-test
run_quiet_step publication-ownership .lake/build/bin/beam-publication-test
run_quiet_step broker-open-docs .lake/build/bin/beam-broker-open-docs-test
run_quiet_step worker-recovery python3 tests/test-worker-recovery.py
run_quiet_step cli-daemon python3 tests/lib/process_watchdog.py \
  --timeout 90 -- .lake/build/bin/beam-cli-daemon-test
run_quiet_step interrupt-watcher python3 tests/test-interrupt-watcher.py
run_quiet_step feedback .lake/build/bin/beam-feedback-test
run_quiet_step mcp-render .lake/build/bin/beam-mcp-render-test
run_quiet_step mcp-projection .lake/build/bin/beam-mcp-projection-test
run_quiet_step installation-manifest python3 tests/test-installation-manifest.py
run_quiet_step installation-construction python3 tests/test-installation-construction.py
run_quiet_step nonstandard-toolchain python3 tests/lib/process_watchdog.py \
  --timeout 180 -- python3 tests/test-nonstandard-toolchain.py
run_quiet_step installation-lookup python3 tests/test-installation-lookup.py
run_quiet_step installation-entrypoints python3 tests/test-installation-entrypoints.py
run_quiet_step lake-helper-lifetime python3 tests/lib/process_watchdog.py \
  --timeout 180 -- python3 tests/test-lake-helper-lifetime.py
run_quiet_step lake-save-preflight python3 tests/test-lake-save-preflight.py
run_quiet_step save-trace-format python3 tests/test-save-trace-format.py
# Additional gated cancellation schedules need aggregate headroom under load; case deadlines stay bounded.
run_quiet_step save-finalization python3 tests/lib/process_watchdog.py \
  --timeout 240 -- python3 tests/test-save-finalization.py || {
    save_finalization_status=$?
    beam_fast_retain_state=true
    exit "$save_finalization_status"
  }
run_quiet_step mcp-protocol python3 tests/lib/process_watchdog.py \
  --timeout "${BEAM_MCP_PROTOCOL_TEST_WATCHDOG_SECONDS:-240}" -- \
  .lake/build/bin/beam-mcp-protocol-test
run_quiet_step mcp-application python3 tests/test-mcp-application.py
run_quiet_step daemon-smoke .lake/build/bin/beam-daemon-smoke-test
run_quiet_step sync-concurrency .lake/build/bin/beam-sync-concurrency-test
run_quiet_step daemon-save-stream .lake/build/bin/beam-daemon-save-stream-test
run_quiet_step daemon-stream-contract .lake/build/bin/beam-daemon-stream-contract-test
run_quiet_step sync-result .lake/build/bin/beam-sync-result-test
run_quiet_step daemon-backend-startup .lake/build/bin/beam-daemon-backend-startup-test

run_step "installed CLI and MCP contracts" "${installed_contracts[@]}" contracts \
  "$BEAM_TEST_INSTALLATION" "$BEAM_TEST_PROJECT"
run_quiet_step "installed MCP protocol families" python3 tests/lib/process_watchdog.py \
  --timeout "${BEAM_MCP_SMOKE_WATCHDOG_SECONDS:-600}" -- \
  python3 tests/lib/installed-mcp-smoke.py "$BEAM_TEST_INSTALLATION/bin/lean-beam-mcp" "$BEAM_TEST_PROJECT"
