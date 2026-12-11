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
# Sync the locked dev environment with the host's uv state before HOME moves into scratch.
beam_python="$(uv --no-config run --locked --no-env-file python -c 'import sys; print(sys.executable)')"
. tests/lib/ci-steps.sh
BEAM_TEST_SUITE=macos-platform
platform_state_root="$(mktemp -d /tmp/beam-macos-platform-XXXXXX)"
trap 'rm -rf -- "$platform_state_root"' EXIT
beam_test_configure_env construction "$platform_state_root"

run_step "build platform fixtures" lake build \
  Beam.LSP:shared beam-cli beam-daemon lean-beam-mcp beam-install-runtime \
  beam-lake-helper-client-fixture beam-test-engine beam-test-peer beam-installation-stage-fixture

beam_test_configure_env execution "$platform_state_root"
export BEAM_SESSION_ROOT="$platform_state_root/sessions"
export LEAN_ABORT_ON_PANIC=1
engine_scratch="$platform_state_root/engine"
mkdir "$engine_scratch"
for prefix in cli.args. cli.presentation. cli.daemon-control. cli.broker-client. system.stderr-capture. broker.output.; do
  run_step "Lean ${prefix%.}" env -u BEAM_SESSION_ROOT python3 tests/lib/process_watchdog.py \
    --timeout 90 -- .lake/build/bin/beam-test-engine --filter "$prefix" --scratch "$engine_scratch"
done
run_step "installed entrypoints" env PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 "$beam_python" -m pytest -c pyproject.toml -p no:cacheprovider -m component tests/py/test_installation_entrypoints.py
# Slow already runs the focused shell installation publication checks. Keep prune's planning and
# refusal cases in this PR profile; the exhaustive installer suite owns the one real prune.
run_step "Lean installation.prune" env -u BEAM_SESSION_ROOT python3 tests/lib/process_watchdog.py \
  --timeout 90 -- .lake/build/bin/beam-test-engine --filter installation.prune. --scratch "$engine_scratch"
