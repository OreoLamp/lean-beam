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
# shellcheck source=tests/lib/install-fixtures.sh
. tests/lib/install-fixtures.sh
system_python="$(python3 -c 'import sys; print(sys.executable)')"

# Under the runner, TMPDIR is its owned scratch. Allocate there so the runner's cleanup also
# covers these roots after a watchdog kill; standalone runs keep the documented scratch base.
if [ -n "${BEAM_TEST_ENV_ROOT:-}" ]; then
  export BEAM_TEST_TMP_ROOT="$TMPDIR"
fi
outside_root=""
fixture_allocation=""
cleanup() {
  local root
  for root in "$outside_root" "$fixture_allocation"; do
    [ -z "$root" ] || beam_test_remove_owned_tmp_tree "$root"
  done
}
trap cleanup EXIT
beam_test_mktemp_dir outside_root defensive-outside
beam_test_mktemp_dir fixture_allocation beam-overlay-git
fixture_root="$(cd "$fixture_allocation" && pwd -P)"

# Frozen paths are emitted as shell source; spaces and a literal dollar must survive generation.
unset BEAM_GUARD_LITERAL_PATH
literal_bin="$fixture_root/commands \$BEAM_GUARD_LITERAL_PATH"
mkdir -p "$literal_bin"
python3 - "$literal_bin" <<'PYTHON'
from pathlib import Path
import shutil
import sys

binary = Path(sys.argv[1])
(binary / "python3").symlink_to(sys.executable)
(binary / "mkdir").symlink_to(shutil.which("mkdir"))
PYTHON

if ! PATH="$literal_bin:$PATH" bash scripts/validate-defensive.sh -- bash -eu -c '
  if [ ! -d .git ] || [ "$(git rev-parse --absolute-git-dir)" != "$(pwd -P)/.git" ]; then
    echo "validation clone Git metadata points outside its owned directory" >&2
    exit 1
  fi

  [ "$HOME" = "$BEAM_VALIDATION_ROOT/home" ] || {
    echo "unexpected HOME inside defensive validation: $HOME" >&2
    exit 1
  }

  [ "$CODEX_HOME" = "$BEAM_VALIDATION_ROOT/codex" ] || {
    echo "unexpected CODEX_HOME inside defensive validation: $CODEX_HOME" >&2
    exit 1
  }

  [ "$CLAUDE_HOME" = "$BEAM_VALIDATION_ROOT/claude" ] || {
    echo "unexpected CLAUDE_HOME inside defensive validation: $CLAUDE_HOME" >&2
    exit 1
  }

  [ "$TMPDIR" = "$BEAM_VALIDATION_ROOT/tmp" ] || {
    echo "unexpected TMPDIR inside defensive validation: $TMPDIR" >&2
    exit 1
  }
  [ "$BEAM_TEST_TMP_ROOT" = "$TMPDIR" ] || {
    echo "BEAM_TEST_TMP_ROOT is not bound to the validation scratch directory" >&2
    exit 1
  }

  # A test may shadow python3 to record its own child commands. The guard must keep its
  # original interpreter: trusting this stub would turn every operand into an allowed path.
  mkdir -p "$HOME/stub-bin"
  cat > "$HOME/stub-bin/python3" <<STUB
#!/bin/sh
printf "%s\n" "$BEAM_VALIDATION_ROOT"
STUB
  chmod +x "$HOME/stub-bin/python3"
  export PATH="$HOME/stub-bin:$PATH"

  mkdir -p "$HOME/allowed-dir"
  rm -rf "$HOME/allowed-dir"

  rewritten_tmp="$(mktemp -d /tmp/beam-rewrite-XXXXXX)"
  case "$rewritten_tmp" in
    "$TMPDIR"/beam-rewrite-*)
      ;;
    *)
      echo "expected mktemp template rewrite into validation root, got $rewritten_tmp" >&2
      exit 1
      ;;
  esac
  rm -rf "$rewritten_tmp"

  blocked_path="$1"
  if rm -rf "$blocked_path" > /dev/null 2>&1; then
    echo "expected defensive validation wrapper to block rm outside the validation root" >&2
    exit 1
  fi
' defensive-smoke "$outside_root"; then
  echo "expected defensive validation smoke test to succeed" >&2
  exit 1
fi

if [ ! -d "$outside_root" ]; then
  echo "expected defensive validation wrapper to leave outside temp root intact" >&2
  exit 1
fi

# Build a tiny local project for the real uv launch. Its empty dependency set and explicit system
# Python keep this bootstrap offline and independent of a user-installed Python store.
uv_project="$fixture_root/uv-probe-project"
git -c init.defaultBranch=fixture init -q "$uv_project"
mkdir -p "$uv_project/scripts" "$uv_project/tests/lib" "$uv_project/tests/beam_test"
cp scripts/validate-defensive.sh scripts/beam-test.sh "$uv_project/scripts/"
cp tests/lib/test-env.sh tests/lib/tmp-guards.sh "$uv_project/tests/lib/"
cp tests/beam_test/test_env.py "$uv_project/tests/beam_test/"
cat > "$uv_project/pyproject.toml" <<'TOML'
[project]
name = "defensive-uv-probe"
version = "0.1.0"
requires-python = ">=3.9"
TOML
UV_OFFLINE=1 UV_NO_CACHE=0 \
  UV_PYTHON="$system_python" \
  UV_CACHE_DIR="$fixture_root/uv-lock-cache" \
  UV_PYTHON_INSTALL_DIR="$fixture_root/uv-lock-python" \
  uv --no-config lock --offline --project "$uv_project"
git -C "$uv_project" config user.name 'UV Probe Fixture'
git -C "$uv_project" config user.email 'uv-probe@example.invalid'
git -C "$uv_project" add .
git -C "$uv_project" commit --no-gpg-sign -q -m 'create minimal uv project'

# The real launcher must hand uv the clone and owned destinations after hostile selectors and
# config have been present at the validator boundary. No suite work is needed: uv runs a receipt
# executable from the project's no-sync environment and reports its effective settings.
uv_probe_bin="$fixture_root/uv-probe-bin"
mkdir -p "$uv_probe_bin"
cat > "$uv_probe_bin/beam-test" <<'PYTHON'
#!/usr/bin/env python3
import json
import os
import subprocess
import sys
from pathlib import Path

root = Path(os.environ["BEAM_VALIDATION_ROOT"])
clone = root / "clone"
assert sys.argv[1:] == ["slow"], sys.argv[1:]
assert Path.cwd() == clone, Path.cwd()
assert Path(sys.prefix) == clone / ".venv", sys.prefix
assert Path(os.environ["BEAM_TEST_TMP_ROOT"]) == root / "tmp"
assert Path(os.environ["TMPDIR"]) == root / "tmp"
assert Path(os.environ["BEAM_TEST_EVIDENCE_ROOT"]) == root / "evidence"
for key in (
    "UV_PROJECT",
    "UV_PROJECT_ENVIRONMENT",
    "UV_WORKING_DIR",
    "UV_CONFIG_FILE",
    "UV_ENV_FILE",
    "UV_NO_PROJECT",
    "UV_ISOLATED",
):
    assert key not in os.environ, f"launcher leaked {key}"
assert Path(os.environ["VIRTUAL_ENV"]) == clone / ".venv", os.environ.get("VIRTUAL_ENV")
base_prefix = subprocess.run(
    [os.environ["UV_PYTHON"], "-c", "import sys; print(sys.base_prefix)"],
    check=True,
    text=True,
    capture_output=True,
).stdout.strip()
assert Path(sys.base_prefix) == Path(base_prefix), (sys.base_prefix, base_prefix)

cache_dir = subprocess.run(["uv", "cache", "dir"], check=True, text=True, capture_output=True).stdout.strip()
python_dir = subprocess.run(["uv", "python", "dir"], check=True, text=True, capture_output=True).stdout.strip()
assert Path(cache_dir) == root / "uv-cache", cache_dir
assert Path(python_dir) == root / "uv-python", python_dir
(root / "uv-effective.json").write_text(
    json.dumps({"prefix": sys.prefix, "cache": cache_dir, "python_dir": python_dir}),
    encoding="utf-8",
)
PYTHON
chmod +x "$uv_probe_bin/beam-test"
cat > "$outside_root/foreign-uv.toml" <<EOF
cache-dir = "$outside_root/poison-cache"
EOF
if ! probe_root="$(BEAM_TEST_TMP_ROOT="$outside_root" \
  BEAM_TEST_EVIDENCE_ROOT="$outside_root/poison-evidence" \
  UV_PROJECT="$outside_root/poison-project" \
  UV_PROJECT_ENVIRONMENT="$outside_root/poison-venv" \
  UV_WORKING_DIR="$outside_root/poison-working-dir" \
  UV_CONFIG_FILE="$outside_root/foreign-uv.toml" \
  UV_ENV_FILE="$outside_root/foreign.env" \
  VIRTUAL_ENV="$outside_root/poison-virtual-env" \
  UV_NO_PROJECT=1 UV_ISOLATED=1 UV_NO_SYNC=1 UV_OFFLINE=1 UV_NO_CACHE=0 \
  UV_CACHE_DIR="$outside_root/poison-cache" \
  UV_PYTHON_INSTALL_DIR="$outside_root/poison-python" \
  UV_PYTHON="$system_python" \
  PATH="$uv_probe_bin:$PATH" \
  bash "$uv_project/scripts/validate-defensive.sh" --print-root -- bash -eu -c '
    ./scripts/beam-test.sh slow
    [ -s "$BEAM_VALIDATION_ROOT/uv-effective.json" ]
  ')"; then
  echo "expected the controlled defensive launcher to preserve effective uv paths" >&2
  exit 1
fi
case "$probe_root" in
  "$(cd "$outside_root" && pwd -P)"/beam-validate-*) ;;
  *) echo "validation root did not use the requested scratch base: $probe_root" >&2; exit 1 ;;
esac
[ ! -e "$probe_root" ] || { echo "defensive validation left scratch behind: $probe_root" >&2; exit 1; }
for poison_path in \
  "$outside_root/poison-cache" \
  "$outside_root/poison-python" \
  "$outside_root/poison-evidence" \
  "$outside_root/poison-project" \
  "$outside_root/poison-venv" \
  "$outside_root/poison-working-dir" \
  "$outside_root/poison-virtual-env"; do
  if [ -e "$poison_path" ]; then
    echo "defensive launcher wrote to ambient path: $poison_path" >&2
    exit 1
  fi
done

# A selected scratch base is honored for the validation root, while the child's scratch and
# evidence roots stay beneath that root. The wrapper must preserve the command's exact failure.
# Evidence the failed command recorded is copied to a new child of the requested root, resolved
# from the invoking directory; entries already in that root are left exactly as they were.
requested_evidence="$outside_root/requested evidence"
mkdir -p "$requested_evidence/beam-validate-evidence-existing"
printf '%s\n' 'caller file' > "$requested_evidence/keep.txt"
printf '%s\n' 'earlier packet' > "$requested_evidence/beam-validate-evidence-existing/trace.txt"
repo_dir="$PWD"
set +e
evidence_log="$(cd "$outside_root" && BEAM_TEST_TMP_ROOT="$outside_root" BEAM_TEST_EVIDENCE_ROOT="requested evidence" \
  bash "$repo_dir/scripts/validate-defensive.sh" -- bash -eu -c '
    [ "$BEAM_TEST_TMP_ROOT" = "$TMPDIR" ]
    [ "$BEAM_TEST_EVIDENCE_ROOT" = "$BEAM_VALIDATION_ROOT/evidence" ]
    mkdir -p "$BEAM_TEST_EVIDENCE_ROOT/packet"
    printf "%s\n" "failed run" > "$BEAM_TEST_EVIDENCE_ROOT/packet/trace.txt"
    exit 23
  ' 2>&1)"
failure_status=$?
set -e
if [ "$failure_status" -ne 23 ]; then
  echo "expected defensive validation to propagate exit 23, got $failure_status: $evidence_log" >&2
  exit 1
fi
"$system_python" - "$requested_evidence" "$outside_root" "$evidence_log" <<'PYTHON'
import sys
from pathlib import Path

requested, outside, log = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
assert (requested / "keep.txt").read_text() == "caller file\n"
existing = requested / "beam-validate-evidence-existing"
assert [p.name for p in existing.iterdir()] == ["trace.txt"]
assert (existing / "trace.txt").read_text() == "earlier packet\n"
(copied,) = [p for p in requested.iterdir() if p.name not in {"keep.txt", existing.name}]
assert copied.name.startswith("beam-validate-evidence-"), copied
assert (copied / "packet/trace.txt").read_text() == "failed run\n"
assert f"copied test evidence to {copied}" in log, log
leftover = sorted(p.name for p in outside.glob("beam-validate-*"))
assert not leftover, f"validation root was not removed: {leftover}"
PYTHON

# Both source shapes are explicit fixtures; CI's checkout shape must not choose coverage.
fixture_checkout="$fixture_root/ordinary"
linked_checkout="$fixture_root/linked"
git -c init.defaultBranch=fixture init -q "$fixture_checkout"
mkdir -p "$fixture_checkout/scripts" "$fixture_checkout/tests/lib" "$fixture_checkout/tests/beam_test"
cp scripts/validate-defensive.sh "$fixture_checkout/scripts/"
cp tests/lib/test-env.sh "$fixture_checkout/tests/lib/"
cp tests/lib/tmp-guards.sh "$fixture_checkout/tests/lib/"
cp tests/beam_test/test_env.py "$fixture_checkout/tests/beam_test/"
printf '%s\n' 'committed fixture' > "$fixture_checkout/overlay.txt"
git -C "$fixture_checkout" config user.name 'Original Fixture'
git -C "$fixture_checkout" config user.email 'original-fixture@example.invalid'
git -C "$fixture_checkout" add .
git -C "$fixture_checkout" commit --no-gpg-sign -q -m 'create isolated overlay fixture'
git -C "$fixture_checkout" worktree add -q -b linked-fixture "$linked_checkout"
[ -d "$fixture_checkout/.git" ]
[ -f "$linked_checkout/.git" ]

# shellcheck disable=SC2016
source_shape_command='
  [ -d .git ]
  [ "$(git rev-parse --absolute-git-dir)" = "$(pwd -P)/.git" ]
  grep -qxF "uncommitted overlay" overlay.txt
  fixture_head="$(git rev-parse HEAD)"
  git config user.name "Disposable Validation"
  git config user.email "disposable-validation@example.invalid"
  git commit --allow-empty --no-gpg-sign -q -m "commit inside defensive clone"
  [ "$(git rev-parse HEAD)" != "$fixture_head" ]
'
run_source_shape_validation() {
  local checkout="$1" command_path="${2:-$PATH}"
  PATH="$command_path" bash "$checkout/scripts/validate-defensive.sh" -- \
    bash -eu -c "$source_shape_command"
}

for fixture_source in "$fixture_checkout" "$linked_checkout"; do
  fixture_head="$(git -C "$fixture_source" rev-parse HEAD)"
  fixture_branch="$(git -C "$fixture_source" symbolic-ref HEAD)"
  printf '%s\n' 'uncommitted overlay' > "$fixture_source/overlay.txt"
  fixture_copy="$fixture_root/copy-$(basename "$fixture_source")"
  mkdir -p "$fixture_copy"
  beam_test_overlay_install_source "$fixture_source" "$fixture_copy"
  if [ -e "$fixture_copy/.git" ]; then
    echo "installer source overlay copied foreign Git metadata from $fixture_source" >&2
    exit 1
  fi
  git -c init.defaultBranch=disposable init -q "$fixture_copy"
  if [ ! -d "$fixture_copy/.git" ] ||
      [ "$(git -C "$fixture_copy" rev-parse --absolute-git-dir)" != "$fixture_copy/.git" ]; then
    echo "installer source overlay copied foreign Git metadata from $fixture_source" >&2
    exit 1
  fi
  grep -qxF 'uncommitted overlay' "$fixture_copy/overlay.txt"
  git -C "$fixture_copy" config user.name 'Disposable Fixture'
  git -C "$fixture_copy" config user.email 'disposable-fixture@example.invalid'
  git -C "$fixture_copy" commit --allow-empty --no-gpg-sign -q -m 'commit inside installer copy'
  [ "$(git -C "$fixture_copy" rev-parse HEAD)" != "$fixture_head" ]

  run_source_shape_validation "$fixture_source"
  [ "$(git -C "$fixture_source" rev-parse HEAD)" = "$fixture_head" ]
  [ "$(git -C "$fixture_source" symbolic-ref HEAD)" = "$fixture_branch" ]
  [ "$(git -C "$fixture_source" config user.name)" = 'Original Fixture' ]
  [ "$(git -C "$fixture_source" config user.email)" = 'original-fixture@example.invalid' ]
done

# A missing overlay must fail before a later successful commit can mask it. The no-op rsync
# leaves the committed bytes in the defensive clone; bash -e must propagate the failed grep.
fault_bin="$fixture_root/fault-bin"
mkdir -p "$fault_bin"
cat > "$fault_bin/rsync" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$fault_bin/rsync"
set +e
run_source_shape_validation "$fixture_checkout" "$fault_bin:$PATH"
overlay_status=$?
set -e
if [ "$overlay_status" -eq 0 ]; then
  echo "expected a missing overlay assertion to fail before the clone commit" >&2
  exit 1
fi

# The default is one controlled launcher run of the installer and Slow in the disposable clone.
# The lint, Lake and installer stubs record any direct call the default must no longer make.
# Stubs keep this a dispatch check and do not enter any Lean or installed workflow.
default_receipt="$fixture_root/default-dispatch.txt"
fake_bin="$fixture_root/default-bin"
mkdir -p "$fake_bin" "$fixture_checkout/scripts" "$fixture_checkout/tests"
cat > "$fixture_checkout/scripts/lint-shell.sh" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' lint > "$BEAM_DEFENSIVE_RECEIPT"
SH
cat > "$fixture_checkout/tests/test-beam-install.sh" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' install >> "$BEAM_DEFENSIVE_RECEIPT"
SH
cat > "$fake_bin/lake" <<'SH'
#!/usr/bin/env bash
set -eu
[ "$*" = "build beam-cli" ]
printf '%s\n' lake >> "$BEAM_DEFENSIVE_RECEIPT"
SH
cat > "$fixture_checkout/scripts/beam-test.sh" <<'SH'
#!/usr/bin/env bash
set -eu
[ "$PWD" = "$BEAM_VALIDATION_ROOT/clone" ]
[ "$#" -eq 2 ] && [ "$1" = install ] && [ "$2" = slow ]
printf 'beam-test %s %s\n' "${PWD##*/}" "$*" >> "$BEAM_DEFENSIVE_RECEIPT"
exit "${BEAM_TEST_DEFAULT_STATUS:-0}"
SH
chmod +x "$fixture_checkout/scripts/lint-shell.sh" \
  "$fixture_checkout/tests/test-beam-install.sh" \
  "$fake_bin/lake" \
  "$fixture_checkout/scripts/beam-test.sh"
PATH="$fake_bin:$PATH" BEAM_DEFENSIVE_RECEIPT="$default_receipt" \
  bash "$fixture_checkout/scripts/validate-defensive.sh"
cat > "$fixture_root/default-expected.txt" <<'EOF'
beam-test clone install slow
EOF
diff -u "$fixture_root/default-expected.txt" "$default_receipt"

set +e
PATH="$fake_bin:$PATH" BEAM_DEFENSIVE_RECEIPT="$default_receipt" BEAM_TEST_DEFAULT_STATUS=23 \
  bash "$fixture_checkout/scripts/validate-defensive.sh"
default_status=$?
set -e
if [ "$default_status" -ne 23 ]; then
  echo "expected default Slow status 23 to propagate, got $default_status" >&2
  exit 1
fi
