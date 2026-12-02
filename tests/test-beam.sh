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

bash scripts/lint-shell.sh
bash tests/test-beam-fast.sh
bash tests/test-beam-slow.sh
bash tests/test-beam-install.sh
