#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# Legacy runner adapter. The Python policy owns the names and values. -E ignores Python
# startup overrides while bootstrapping with the system interpreter, before uv is needed.
beam_test_configure_env() {
  local test_env_action test_env_key test_env_value
  while IFS= read -r -d '' test_env_action; do
    case "$test_env_action" in
      set)
        IFS= read -r -d '' test_env_key && IFS= read -r -d '' test_env_value || break
        export "$test_env_key=$test_env_value" || return 1
        ;;
      unset)
        IFS= read -r -d '' test_env_key || break
        unset "$test_env_key" || return 1
        ;;
      done) umask 022; return 0 ;;
      *) break ;;
    esac
  done < <(python3 -E -S "${BASH_SOURCE[0]%/*}/../beam_test/test_env.py" "$@")
  echo "could not configure the Beam test environment" >&2
  return 1
}

beam_test_host_skip() {
  python3 -E -S "${BASH_SOURCE[0]%/*}/../beam_test/host_skips.py" "$@"
}

beam_test_require_loopback() {
  beam_test_host_skip loopback
}
