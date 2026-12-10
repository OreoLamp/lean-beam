#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# Legacy runner adapter. The Python policy owns the names and values. -E ignores Python
# startup overrides while bootstrapping with the system interpreter, before uv is needed.
beam_test_configure_env() {
  beam_test_require_tools python3 || return
  local test_env_action test_env_key test_env_value test_env_delta
  # Capture the result synchronously so the producer is reaped before starting the suite.
  test_env_delta="$(python3 -E -S "${BASH_SOURCE[0]%/*}/../beam_test/legacy.py" env "$@")" || return
  while IFS= read -r test_env_action; do
    case "$test_env_action" in
      set)
        if ! IFS= read -r test_env_key || ! IFS= read -r test_env_value; then
          break
        fi
        printf -v test_env_value '%b' "$test_env_value"
        export "$test_env_key=$test_env_value" || return 1
        ;;
      unset)
        IFS= read -r test_env_key || break
        unset "$test_env_key" || return 1
        ;;
      done)
        # Bash keeps these readonly, so the Python policy leaves un-exporting them to the shell.
        export -n SHELLOPTS BASHOPTS
        umask 022
        return 0
        ;;
      *) break ;;
    esac
  done <<< "$test_env_delta"
  echo "could not configure the Beam test environment" >&2
  return 1
}

beam_test_host_skip() {
  python3 -E -S "${BASH_SOURCE[0]%/*}/../beam_test/legacy.py" host-skip "$@"
}

beam_test_require_loopback() {
  python3 -E -S "${BASH_SOURCE[0]%/*}/../beam_test/legacy.py" loopback
}

beam_test_require_tools() {
  local tool
  for tool in "$@"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "missing test prerequisite: install $tool and put it on PATH" >&2
      return 1
    fi
  done
}

beam_test_preflight() {
  python3 -E -S "${BASH_SOURCE[0]%/*}/../beam_test/legacy.py" "$@"
}

beam_test_admit_installation() {
  BEAM_TEST_INSTALLATION="$(beam_test_preflight installation "$@")" || return
  export BEAM_TEST_INSTALLATION
}
