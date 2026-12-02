#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Author: Emilio J. Gallego Arias

set -euo pipefail

# Child slices enter the repository before starting their tools.
if [ -n "${BEAM_TEST_INSTALLATION:-}" ] && [[ "$BEAM_TEST_INSTALLATION" != /* ]]; then
  export BEAM_TEST_INSTALLATION="$PWD/$BEAM_TEST_INSTALLATION"
fi
unset CDPATH
cd "$(dirname "$0")/.."
# shellcheck source=tests/lib/test-env.sh
. tests/lib/test-env.sh
beam_test_configure_env startup

run_wrapper_slice() {
  local label="$1"
  local script="$2"
  echo "[beam-wrapper] starting $label"
  if ! bash "$script"; then
    echo "[beam-wrapper] failed: $label ($script)" >&2
    return 1
  fi
  echo "[beam-wrapper] passed: $label"
}

run_wrapper_slice "probe" tests/test-beam-wrapper-probe.sh
run_wrapper_slice "runtime" tests/test-beam-wrapper-runtime.sh
run_wrapper_slice "toolchain selection" tests/test-beam-wrapper-toolchain.sh
run_wrapper_slice "sync/save" tests/test-beam-wrapper-sync-save.sh
run_wrapper_slice "handles" tests/test-beam-wrapper-handle.sh
run_wrapper_slice "diagnostics" tests/test-beam-wrapper-diagnostics.sh
