#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Author: Emilio J. Gallego Arias

set -euo pipefail

unset CDPATH
cd "$(dirname "$0")/.."

# shellcheck source=tests/lib/ci-steps.sh
. tests/lib/ci-steps.sh
# shellcheck source=tests/lib/tmp-guards.sh
. tests/lib/tmp-guards.sh
# shellcheck source=tests/lib/test-env.sh
. tests/lib/test-env.sh
beam_test_configure_env construction
beam_test_require_loopback
# shellcheck source=tests/lib/install-fixtures.sh
. tests/lib/install-fixtures.sh

BEAM_TEST_SUITE="${BEAM_TEST_SUITE:-beam-slow}"

beam_test_mktemp_dir tmp_env_root beam-daemon-env

cleanup() {
  beam_test_remove_owned_tmp_tree "$tmp_env_root" beam-daemon-env
}
trap cleanup EXIT

toolchain="$(awk 'NR==1 {print $1}' lean-toolchain)"
fixture_toolchain="$(awk 'NR==1 {print $1}' tests/save_olean_project/lean-toolchain)"

run_step "install publication" bash tests/test-install-publication.sh
run_step "install lock cleanup" bash tests/test-install-lock.sh
run_step "wait helpers" python3 tests/test-wait.py

run_step "build" lake build \
  Beam.LSP:shared \
  beam-cli \
  beam-daemon \
  beam-lake-helper-client-fixture \
  lean-beam-mcp \
  beam-install-runtime

beam_test_configure_env construction "$tmp_env_root"
beam_test_seed_elan_home "$HOME/.elan" "${ELAN_HOME:-}" require "$toolchain" "$fixture_toolchain"
export ELAN_HOME="$HOME/.elan"
run_step "construct complete test installation" env \
  BEAM_INSTALL_ROOT="$tmp_env_root/install-root" BEAM_BIN_HOME="$tmp_env_root/bin" \
  bash scripts/install-beam.sh --dont-ask --toolchain "$toolchain" --toolchain "$fixture_toolchain"
beam_test_configure_env execution "$tmp_env_root"
BEAM_TEST_INSTALLATION="$(cd -P "$tmp_env_root/install-root/current" && pwd)"
export BEAM_TEST_INSTALLATION

mcp_stdio_timeout="${BEAM_MCP_STDIO_TIMEOUT:-60}"
run_step "MCP stdio stress" env BEAM_MCP_STDIO_SERVER_TRACE="${BEAM_MCP_STDIO_SERVER_TRACE:-1}" \
  python3 tests/test-mcp-stdio.py \
    --iterations "${BEAM_MCP_STDIO_ITERATIONS:-4}" \
    --restart-cycles "${BEAM_MCP_STDIO_RESTART_CYCLES:-3}" \
    --timeout "$mcp_stdio_timeout"

run_step "MCP multi-toolchain workspaces" \
  python3 tests/test-mcp-stdio.py \
    --scenario multi-toolchain-workspaces \
    --timeout "$mcp_stdio_timeout"

run_step "wrapper daemon tests" bash tests/test-beam-wrapper-daemon.sh

run_step "wrapper tests" bash tests/test-beam-wrapper.sh

if [ "$(uname -s)" = "Linux" ]; then
  run_step "sandbox wrapper tests" bash tests/test-beam-wrapper-sandbox.sh
fi

run_step "save replay tests" bash tests/test-beam-save-olean.sh

run_step "save import basis" \
  python3 tests/lib/process_watchdog.py --timeout 900 -- python3 tests/test-save-import-basis.py

run_step "recovery plans" \
  python3 tests/lib/process_watchdog.py --timeout 600 -- python3 tests/test-recovery-plan.py

run_step "checkpoint output hashes" \
  python3 tests/lib/process_watchdog.py --timeout 300 -- python3 tests/test-beam-checkpoint-hashes.py
