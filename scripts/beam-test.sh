#!/usr/bin/env -S bash -p
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# Privileged mode suppresses caller-provided Bash startup hooks before this file runs.
set -euo pipefail

unset CDPATH
cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
# shellcheck source=tests/lib/test-env.sh
. tests/lib/test-env.sh
beam_test_configure_env startup
export -n SHELLOPTS BASHOPTS
unset UV_PROJECT_ENVIRONMENT UV_PROJECT UV_WORKING_DIR UV_CONFIG_FILE UV_ENV_FILE VIRTUAL_ENV
unset UV_NO_PROJECT UV_ISOLATED
exec uv --no-config run --locked --no-env-file --project "$PWD" beam-test "$@"
