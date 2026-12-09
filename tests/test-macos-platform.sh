#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# Standalone checks supplementing native qualification in the macOS PR profile. Native
# qualification owns the portable process, filesystem, manifest, staging, and lookup checks.
set -euo pipefail
unset CDPATH
cd "$(dirname "$0")/.."
# shellcheck source=tests/lib/test-env.sh
. tests/lib/test-env.sh
beam_test_configure_env construction
. tests/lib/ci-steps.sh
BEAM_TEST_SUITE=macos-platform
platform_state_root="$(mktemp -d /tmp/beam-macos-platform-XXXXXX)"
trap 'rm -rf -- "$platform_state_root"' EXIT
beam_test_configure_env construction "$platform_state_root"

run_step "build platform fixtures" lake build \
  Beam.LSP:shared beam-cli beam-daemon lean-beam-mcp beam-install-runtime \
  beam-lake-helper-client-fixture beam-fast-test beam-installation-stage-fixture

beam_test_configure_env execution "$platform_state_root"
export BEAM_SESSION_ROOT="$platform_state_root/sessions"
export LEAN_ABORT_ON_PANIC=1
for prefix in cli.args. cli.presentation. cli.daemon-control. cli.broker-client. cli.stderr-capture. broker.output.; do
  run_step "Lean ${prefix%.}" env -u BEAM_SESSION_ROOT python3 tests/lib/process_watchdog.py \
    --timeout 90 -- .lake/build/bin/beam-fast-test --filter "$prefix"
done
run_step "installed entrypoints" uv --no-config run --locked --no-env-file python -m pytest -c pyproject.toml -p no:cacheprovider -m component tests/py/test_installation_entrypoints.py
# Slow already runs the focused shell installation publication checks. Keep prune's planning and
# refusal cases in this PR profile; the exhaustive installer suite owns the one real prune.
run_step "Lean installation.prune" env -u BEAM_SESSION_ROOT python3 tests/lib/process_watchdog.py \
  --timeout 90 -- .lake/build/bin/beam-fast-test --filter installation.prune.
