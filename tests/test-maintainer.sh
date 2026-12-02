#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Author: Emilio J. Gallego Arias

set -euo pipefail

unset CDPATH
cd "$(dirname "$0")/.."
# shellcheck source=tests/lib/test-env.sh
. tests/lib/test-env.sh
beam_test_configure_env startup

python3 tests/test-extended-ci.py
python3 tests/test-toolchain-compat-owner.py

if [ -n "$(git status --short --untracked-files=no)" ]; then
  beam_test_host_skip codex-harness "use a clean checkout to exercise task creation"
else
  bash tests/test-codex-harness.sh
fi

bash tests/test-validate-defensive.sh
