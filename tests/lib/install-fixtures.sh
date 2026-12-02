#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Author: Emilio J. Gallego Arias

# Shared helper functions for installer tests. Callers provide the install-test
# globals such as tmp_root, host_elan_home, source_checkout, and validated_toolchains.
# shellcheck disable=SC2154

# shellcheck source=tests/lib/tmp-guards.sh
. tests/lib/tmp-guards.sh

beam_test_overlay_install_source() {
  rsync -a \
    --exclude='.git' \
    --exclude='.lake/' \
    --exclude='.beam/' \
    --exclude='.codex-worktrees/' \
    --exclude='.venv/' --exclude='.pytest_cache/' --exclude='.native-test/' \
    "$1"/ "$2"/
}

expect_owned_tmp_dir() {
  beam_test_expect_owned_tmp_dir "$1" beam-install
}

expect_path_within_tmp_root() {
  beam_test_expect_path_within_owned_tmp_dir "$1" "$tmp_root" beam-install
}

remove_tmp_tree() {
  local path="$1"
  beam_test_remove_tmp_tree_within_owned_tmp_dir "$path" "$tmp_root" beam-install
}

remove_tmp_file() {
  local path="$1"
  expect_path_within_tmp_root "$path"
  rm -f -- "$path"
}

elan_toolchain_dir_name() {
  printf '%s\n' "$1" | sed 's,/,--,g; s,:,---,g'
}

host_toolchain_dir_for() {
  local host_elan_home="$1"
  local toolchain="$2"
  local normalized=""
  if [ -z "$host_elan_home" ] || [ ! -d "$host_elan_home/toolchains" ]; then
    return 1
  fi
  if [ -d "$host_elan_home/toolchains/$toolchain" ]; then
    printf '%s\n' "$host_elan_home/toolchains/$toolchain"
    return 0
  fi
  normalized="$(elan_toolchain_dir_name "$toolchain")"
  if [ -d "$host_elan_home/toolchains/$normalized" ]; then
    printf '%s\n' "$host_elan_home/toolchains/$normalized"
    return 0
  fi
  return 1
}

beam_test_require_sdk_executables() {
  local sdk="$1" selector="$2"
  if [ ! -x "$sdk/bin/lean" ] || [ ! -x "$sdk/bin/lake" ]; then
    echo "SDK $selector requires executable bin/lean and bin/lake in $sdk; repair that SDK before testing" >&2
    return 1
  fi
}

preseed_elan_home() {
  local target_elan_home="$1"
  shift

  case "$BEAM_INSTALL_TEST_PRESEED_ELAN" in
    0|false|False|FALSE|no|No|NO|off|Off|OFF)
      return 0
      ;;
    auto|1|true|True|TRUE|yes|Yes|YES|on|On|ON|require)
      ;;
    *)
      echo "unknown BEAM_INSTALL_TEST_PRESEED_ELAN mode: $BEAM_INSTALL_TEST_PRESEED_ELAN" >&2
      exit 1
      ;;
  esac

  expect_path_within_tmp_root "$target_elan_home"
  beam_test_seed_elan_home "$target_elan_home" "$host_elan_home" "$BEAM_INSTALL_TEST_PRESEED_ELAN" "$@"
}

# Borrow SDK directories while keeping Elan's writable store in the caller's fixture.
beam_test_seed_elan_home() {
  local target_elan_home="$1"
  local source_elan_home="$2"
  local mode="$3"
  shift 3
  local toolchain host_toolchain_dir target_toolchain_dir
  mkdir -p "$target_elan_home/toolchains" || return
  for toolchain in "$@"; do
    [ -n "$toolchain" ] || continue
    if host_toolchain_dir="$(host_toolchain_dir_for "$source_elan_home" "$toolchain")"; then
      target_toolchain_dir="$target_elan_home/toolchains/$(basename "$host_toolchain_dir")"
      if [ ! -e "$target_toolchain_dir" ]; then
        ln -s "$host_toolchain_dir" "$target_toolchain_dir" || return
      fi
    elif [ "$mode" = "require" ]; then
      echo "host Elan store is missing $toolchain; run: elan toolchain install $toolchain" >&2
      return 1
    fi
  done
}

beam_install_setup_mcp_cli_stubs() {
  local stub_bin="$1"
  local log_path="$2"
  mkdir -p "$stub_bin"
  rm -f -- "$log_path"
  cat > "$stub_bin/codex" <<'SH'
#!/usr/bin/env bash
{
  printf 'codex'
  for arg in "$@"; do
    printf '|%s' "$arg"
  done
  printf '|CODEX_HOME=%s' "${CODEX_HOME:-}"
  printf '\n'
} >> "$BEAM_TEST_MCP_STUB_LOG"
if [ "${1:-}" = "mcp" ] && [ "${2:-}" = "add" ] && [ "${3:-}" = "lean-beam" ]; then
  mkdir -p "${CODEX_HOME:?}"
  {
    if [ -s "$CODEX_HOME/config.toml" ]; then
      printf '\n'
    fi
    # Exercise a valid literal-quoted key so the installer cannot assume a bare key.
    printf "[mcp_servers.'lean-beam']\n"
    printf 'command = "%s"\n' "${5:?}"
    printf 'supports_parallel_tool_calls = false\n'
  } >> "$CODEX_HOME/config.toml"
fi
exit 0
SH
  cat > "$stub_bin/claude" <<'SH'
#!/usr/bin/env bash
{
  printf 'claude'
  for arg in "$@"; do
    printf '|%s' "$arg"
  done
  printf '|HOME=%s' "${HOME:-}"
  printf '\n'
} >> "$BEAM_TEST_MCP_STUB_LOG"
if [ "${1:-}" = "mcp" ] && [ "${2:-}" = "add" ]; then
  python3 - "$HOME/.claude.json" "${7:?}" <<'PY_CLAUDE'
import json
from pathlib import Path
import sys
path = Path(sys.argv[1])
config = json.loads(path.read_text()) if path.exists() else {}
config.setdefault("mcpServers", {})["lean-beam"] = {
    "type": "stdio", "command": sys.argv[2], "args": [],
}
path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(json.dumps(config))
PY_CLAUDE
fi
exit 0
SH
  cat > "$stub_bin/agy" <<'SH'
#!/usr/bin/env bash
{
  printf 'agy'
  for arg in "$@"; do
    printf '|%s' "$arg"
  done
  printf '|HOME=%s' "${HOME:-}"
  printf '\n'
} >> "$BEAM_TEST_MCP_STUB_LOG"
if [ "${1:-}" = "mcp" ] && [ "${2:-}" = "add" ] && [ "${3:-}" = "lean-beam" ]; then
  python3 - "$HOME/.gemini/config/mcp_config.json" "${5:?}" <<'PY_AGY'
import json
from pathlib import Path
import sys
path = Path(sys.argv[1])
config = json.loads(path.read_text()) if path.exists() else {}
config.setdefault("mcpServers", {})["lean-beam"] = {
    "command": sys.argv[2], "disabled": False,
}
path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(json.dumps(config))
PY_AGY
fi
exit 0
SH
  chmod +x "$stub_bin/codex" "$stub_bin/claude" "$stub_bin/agy"
}

beam_install_run_with_mcp_stubs() {
  local stub_bin="$1"
  local log_path="$2"
  shift 2
  preseed_elan_home "$HOME/.elan" ${validated_toolchains[@]+"${validated_toolchains[@]}"} || return
  (
    cd "$source_checkout" || exit
    BEAM_TEST_MCP_STUB_LOG="$log_path" PATH="$stub_bin:$PATH" \
      bash scripts/install-beam.sh --dont-ask "$@" > /dev/null
  )
}

beam_install_run_interactive_from_source() {
  local transcript="$1"
  local install_home="$2"
  local install_root="$3"
  local input_text="$4"
  shift 4
  preseed_elan_home "$install_home/.elan" ${validated_toolchains[@]+"${validated_toolchains[@]}"} || return
  (
    cd "$source_checkout" || exit
    python3 - "$transcript" "$install_home" "$install_root" "$input_text" "$@" <<'PY'
import errno
import os
import pty
import select
import subprocess
import sys

transcript_path = sys.argv[1]
install_home = sys.argv[2]
install_root = sys.argv[3]
input_text = sys.argv[4]
cmd = ["bash", "scripts/install-beam.sh", *sys.argv[5:]]
env = os.environ.copy()
env["HOME"] = install_home
env["BEAM_INSTALL_ROOT"] = install_root

master, slave = pty.openpty()
proc = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=slave, close_fds=True, env=env)
os.close(slave)
if input_text:
    os.write(master, input_text.encode())

chunks = []
while True:
    ready, _, _ = select.select([master], [], [], 0.1)
    if master in ready:
        try:
            data = os.read(master, 4096)
        except OSError as exc:
            if exc.errno == errno.EIO:
                break
            raise
        if not data:
            break
        chunks.append(data)
    if proc.poll() is not None:
        while True:
            try:
                data = os.read(master, 4096)
            except OSError as exc:
                if exc.errno == errno.EIO:
                    break
                raise
            if not data:
                break
            chunks.append(data)
        break

rc = proc.wait()
os.close(master)
with open(transcript_path, "wb") as f:
    f.write(b"".join(chunks))
sys.exit(rc)
PY
  )
}
