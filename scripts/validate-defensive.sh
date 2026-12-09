#!/usr/bin/env bash

# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Author: Emilio J. Gallego Arias

set -euo pipefail

unset CDPATH
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/test-env.sh
. "$repo_root/tests/lib/test-env.sh"
. "$repo_root/tests/lib/tmp-guards.sh"
beam_test_configure_env startup
system_git="$(command -v git)"
system_rm="$(command -v rm)"
system_rsync="$(command -v rsync)"
# Fixture commands may shadow python3 later; guard resolution must keep the real interpreter.
system_python="$(python3 -c 'import sys; print(sys.executable)')"
pre_guard_path="$PATH"

keep_root=0
print_root=0
requested_evidence_root=""
custom_command=()

usage() {
  cat <<'EOF'
Usage:
  bash scripts/validate-defensive.sh [--keep-root] [--print-root]
  bash scripts/validate-defensive.sh [--keep-root] [--print-root] -- <command...>

Default validation command:
  ./scripts/beam-test.py install slow

This script is a maintainer safety wrapper. It clones the current checkout into an owned scratch
root selected by BEAM_TEST_TMP_ROOT (or /tmp),
overlays the working tree state, sets fake HOME/CODEX_HOME/CLAUDE_HOME/TMPDIR, and
prepends guarded filesystem wrappers for the validation run. When BEAM_TEST_EVIDENCE_ROOT is set,
the run writes evidence inside the validation root; at exit, any evidence is copied to a new
beam-validate-evidence-* directory under the requested root. Existing entries there are never
modified.
EOF
}

die() {
  echo "$*" >&2
  exit 1
}

log() {
  echo "[validate-defensive] $*" >&2
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --keep-root)
        keep_root=1
        ;;
      --print-root)
        print_root=1
        ;;
      --)
        shift
        custom_command=("$@")
        return 0
        ;;
      -h|--help|help)
        usage
        exit 0
        ;;
      *)
        die "unknown option: $1"
        ;;
    esac
    shift
  done
}

write_guard_wrapper() {
  local name="$1"
  local real_bin="$2"
  local path="$guard_bin/$name"
  cat >"$path" <<EOF
#!/usr/bin/env bash
set -euo pipefail

real_bin=$(printf '%q' "$real_bin")
validation_root="\${BEAM_VALIDATION_ROOT:?missing BEAM_VALIDATION_ROOT}"

resolve_operand() {
  $(printf '%q' "$system_python") - "\$1" <<'PY'
import os, sys
path = sys.argv[1]
if os.path.isabs(path):
    print(os.path.normpath(path))
else:
    print(os.path.normpath(os.path.join(os.getcwd(), path)))
PY
}

allowed_path() {
  case "\$1" in
    "\$validation_root"|"\$validation_root"/*)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

validate_operand() {
  local resolved
  resolved="\$(resolve_operand "\$1")"
  if ! allowed_path "\$resolved"; then
    echo "defensive validation blocked $name operand outside allowed roots: \$1 -> \$resolved" >&2
    exit 1
  fi
}

rewrite_tmp_template() {
  case "\$1" in
    "\$validation_root"|"\$validation_root"/*)
      printf '%s\n' "\$1"
      ;;
    /tmp/beam-*|/tmp/tmp.*)
      printf '%s/%s\n' "\$validation_root/tmp" "\$(basename "\$1")"
      ;;
    *)
      printf '%s\n' "\$1"
      ;;
  esac
}
EOF

  case "$name" in
    rm)
      cat >>"$path" <<'EOF'
parsing_operands=0
for arg in "$@"; do
  if [ "$parsing_operands" -eq 1 ]; then
    validate_operand "$arg"
    continue
  fi
  case "$arg" in
    --)
      parsing_operands=1
      ;;
    -*)
      ;;
    *)
      validate_operand "$arg"
      ;;
  esac
done
exec "$real_bin" "$@"
EOF
      ;;
    mv)
      cat >>"$path" <<'EOF'
expect_target_dir=0
parsing_operands=0
for arg in "$@"; do
  if [ "$expect_target_dir" -eq 1 ]; then
    validate_operand "$arg"
    expect_target_dir=0
    continue
  fi
  if [ "$parsing_operands" -eq 1 ]; then
    validate_operand "$arg"
    continue
  fi
  case "$arg" in
    --)
      parsing_operands=1
      ;;
    -t)
      expect_target_dir=1
      ;;
    --target-directory=*)
      validate_operand "${arg#*=}"
      ;;
    -*)
      ;;
    *)
      validate_operand "$arg"
      ;;
  esac
done
exec "$real_bin" "$@"
EOF
      ;;
    mktemp)
      cat >>"$path" <<'EOF'
expect_dir_arg=0
parsing_operands=0
rewritten_args=()
for arg in "$@"; do
  if [ "$expect_dir_arg" -eq 1 ]; then
    validate_operand "$arg"
    rewritten_args+=("$arg")
    expect_dir_arg=0
    continue
  fi
  if [ "$parsing_operands" -eq 1 ]; then
    arg="$(rewrite_tmp_template "$arg")"
    validate_operand "$arg"
    rewritten_args+=("$arg")
    continue
  fi
  case "$arg" in
    --)
      parsing_operands=1
      rewritten_args+=("$arg")
      ;;
    -p|--tmpdir)
      expect_dir_arg=1
      rewritten_args+=("$arg")
      ;;
    --tmpdir=*)
      validate_operand "${arg#*=}"
      rewritten_args+=("$arg")
      ;;
    -*)
      rewritten_args+=("$arg")
      ;;
    *)
      arg="$(rewrite_tmp_template "$arg")"
      validate_operand "$arg"
      rewritten_args+=("$arg")
      ;;
  esac
done
	exec "$real_bin" ${rewritten_args[@]+"${rewritten_args[@]}"}
EOF
      ;;
    mkdir)
      cat >>"$path" <<'EOF'
expect_mode_arg=0
parsing_operands=0
for arg in "$@"; do
  if [ "$expect_mode_arg" -eq 1 ]; then
    expect_mode_arg=0
    continue
  fi
  if [ "$parsing_operands" -eq 1 ]; then
    validate_operand "$arg"
    continue
  fi
  case "$arg" in
    --)
      parsing_operands=1
      ;;
    -m)
      expect_mode_arg=1
      ;;
    --mode=*)
      ;;
    -*)
      ;;
    *)
      validate_operand "$arg"
      ;;
  esac
done
exec "$real_bin" "$@"
EOF
      ;;
    rmdir)
      cat >>"$path" <<'EOF'
parsing_operands=0
for arg in "$@"; do
  if [ "$parsing_operands" -eq 1 ]; then
    validate_operand "$arg"
    continue
  fi
  case "$arg" in
    --)
      parsing_operands=1
      ;;
    -*)
      ;;
    *)
      validate_operand "$arg"
      ;;
  esac
done
exec "$real_bin" "$@"
EOF
      ;;
    cp|ln)
      cat >>"$path" <<'EOF'
parsing_operands=0
for arg in "$@"; do
  if [ "$parsing_operands" -eq 1 ]; then
    validate_operand "$arg"
    continue
  fi
  case "$arg" in
    --)
      parsing_operands=1
      ;;
    -*)
      ;;
    *)
      validate_operand "$arg"
      ;;
  esac
done
exec "$real_bin" "$@"
EOF
      ;;
    *)
      die "unknown guard wrapper: $name"
      ;;
  esac
  chmod +x "$path"
}

run_step() {
  local label="$1"
  shift
  log "$label"
  (
    cd "$clone_root"
    "$@"
  )
}

allocated_validation_root=""
beam_test_mktemp_dir allocated_validation_root beam-validate || die "could not allocate validation root"
validation_root="$(beam_test_realpath "$allocated_validation_root")" || die "could not resolve validation root"
clone_root="$validation_root/clone"
guard_bin="$validation_root/bin"
fake_codex_home="$validation_root/codex"
fake_claude_home="$validation_root/claude"

# Copy what the run recorded into a fresh child of the caller's evidence root. Nothing there is
# replaced or removed; if the copy cannot finish, keep the validation root so nothing is lost.
export_evidence() {
  local destination
  [ -n "$requested_evidence_root" ] || return 0
  if [ -z "$(PATH="$pre_guard_path" ls -A -- "$validation_root/evidence" 2>/dev/null)" ]; then
    return 0
  fi
  if PATH="$pre_guard_path" mkdir -p -- "$requested_evidence_root" &&
      destination="$(PATH="$pre_guard_path" mktemp -d "$requested_evidence_root/beam-validate-evidence-XXXXXX")" &&
      PATH="$pre_guard_path" cp -R -- "$validation_root/evidence/." "$destination/"; then
    log "copied test evidence to $destination"
  else
    log "could not copy test evidence to $requested_evidence_root; keeping the validation root"
    keep_root=1
  fi
}

cleanup() {
  export_evidence
  if [ "$keep_root" -eq 1 ]; then
    log "kept validation root: $validation_root"
    return 0
  fi
  PATH="$pre_guard_path" beam_test_expect_owned_tmp_dir "$allocated_validation_root"
  "$system_rm" -rf -- "$allocated_validation_root"
}
trap cleanup EXIT

parse_args "$@"

mkdir -p "$guard_bin" "$fake_codex_home" "$fake_claude_home"
write_guard_wrapper rm "$(command -v rm)"
write_guard_wrapper mv "$(command -v mv)"
write_guard_wrapper mktemp "$(command -v mktemp)"
write_guard_wrapper mkdir "$(command -v mkdir)"
write_guard_wrapper rmdir "$(command -v rmdir)"
write_guard_wrapper cp "$(command -v cp)"
write_guard_wrapper ln "$(command -v ln)"

beam_test_configure_env construction "$validation_root"
export CODEX_HOME="$fake_codex_home"
export CLAUDE_HOME="$fake_claude_home"
export UV_CACHE_DIR="$validation_root/uv-cache"
export UV_PYTHON_INSTALL_DIR="$validation_root/uv-python"
export UV_PROJECT_ENVIRONMENT="$clone_root/.venv"
export BEAM_TEST_TMP_ROOT="$TMPDIR"
if [ -n "${BEAM_TEST_EVIDENCE_ROOT:-}" ]; then
  case "$BEAM_TEST_EVIDENCE_ROOT" in
    /*) requested_evidence_root="$BEAM_TEST_EVIDENCE_ROOT" ;;
    *) requested_evidence_root="$PWD/$BEAM_TEST_EVIDENCE_ROOT" ;;
  esac
  BEAM_TEST_EVIDENCE_ROOT="$validation_root/evidence"
  mkdir -p "$BEAM_TEST_EVIDENCE_ROOT"
  export BEAM_TEST_EVIDENCE_ROOT
fi
export BEAM_VALIDATION_ROOT="$validation_root"
export PATH="$guard_bin:$PATH"

log "cloning checkout into $clone_root"
"$system_git" clone --quiet --no-hardlinks "$repo_root" "$clone_root"
log "overlaying current working tree state"
"$system_rsync" -a --delete \
  --exclude='.git' \
  --exclude='.lake/' \
  --exclude='.native-test/' \
  --exclude='.beam/' \
  --exclude='.codex-worktrees/' \
  --exclude='.venv/' \
  --exclude='.pytest_cache/' \
  "$repo_root"/ "$clone_root"/

if [ "$print_root" -eq 1 ]; then
  printf '%s\n' "$validation_root"
fi

if [ "${#custom_command[@]}" -gt 0 ]; then
  run_step "running custom command" ${custom_command[@]+"${custom_command[@]}"}
else
  run_step "./scripts/beam-test.py install slow" ./scripts/beam-test.py install slow
fi

log "validation completed"
