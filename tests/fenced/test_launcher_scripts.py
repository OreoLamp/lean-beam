# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Launcher scripts: wrapper pass-through (C1) and self-resolution (C7), on the shipped scripts.

The installer copies `scripts/lean-beam`, `scripts/lean-beam-mcp` and `scripts/lean-beam-search`
verbatim into `<installation>/bin`. Each case runs those very files from a scratch installation
whose companions (`libexec/beam-cli`, `libexec/lean-beam-mcp`, and for the search helper
`bin/lean-beam`) are recording stubs, so a status or stream the real `beam-cli` could not be made
to produce is still observable. The contract owned here is what the scripts add around their
companion: exit status and stream bytes unchanged, argv and stdin handed over exactly, the
companion fixed by the script's own resolved location (not by a symlink, `BEAM_HOME`, a checkout
build or `readlink -f`), and the search helper's subcommand-to-argv mapping.

The real `beam-cli` behaviour is owned by `test_cli_process.py`, `test_cli_signals.py`,
`test_cli_output_faults.py` and the installation modules.
"""

import os
import shutil
import subprocess

import pytest

pytestmark = [pytest.mark.component, pytest.mark.skipif(os.name == "nt", reason="POSIX launcher scripts")]

# Records one invocation under $STUB_DIR/records/<n>, then replays $STUB_DIR/stdout.bin and
# stderr.bin and exits with $STUB_EXIT. With STUB_ECHO the stdout is instead the stripped stdin, ">",
# and the last argument, so a chain of invocations shows each step consuming the previous output.
# STUB_EXIT_ON limits the exit status to invocations whose last argument equals it.
STUB = r"""#!/bin/sh
records="$STUB_DIR/records"
mkdir -p "$records"
n=$(ls "$records" | wc -l)
d="$records/$(printf %03d "$n")"
mkdir "$d"
printf '%s' "$0" > "$d/argv0"
printf '%s\0' "$@" > "$d/argv"
printf '%s' "${BEAM_HOME-unset}" > "$d/beam_home"
printf '%s' "${BEAM_WRAPPER_PATH-unset}" > "$d/wrapper_path"
cat > "$d/stdin"
last=""
for a in "$@"; do last="$a"; done
if [ -n "${STUB_ECHO-}" ]; then
  printf '%s>%s\n' "$(cat "$d/stdin")" "$last"
else
  if [ -f "$STUB_DIR/stdout.bin" ]; then cat "$STUB_DIR/stdout.bin"; fi
  if [ -f "$STUB_DIR/stderr.bin" ]; then cat "$STUB_DIR/stderr.bin" >&2; fi
fi
if [ -n "${STUB_EXIT_ON-}" ] && [ "$last" != "$STUB_EXIT_ON" ]; then exit 0; fi
exit "${STUB_EXIT:-0}"
"""

STDOUT = b"stdout \xce\xb1 \xe2\x9c\x93 \xff end"
STDERR = b"stderr \xce\xb2 \x80 end"
# Spaces, an empty string, a leading dash, shell metacharacters, non-ASCII and an embedded newline.
ARGUMENTS = ["plain", "two words", "", "-leading", "--", "$HOME `x` 'q' \"d\" *", "café α", "line\nbreak"]


class Invocation:
    def __init__(self, directory):
        self.argv0 = (directory / "argv0").read_bytes().decode()
        self.argv = [item.decode() for item in (directory / "argv").read_bytes().split(b"\0")[:-1]]
        self.stdin = (directory / "stdin").read_bytes()
        self.beam_home = (directory / "beam_home").read_bytes().decode()
        self.wrapper_path = (directory / "wrapper_path").read_bytes().decode()


class Scratch:
    """A scratch installation `home` whose companions are recording stubs, plus a record directory."""

    def __init__(self, tmp_path, scripts, env):
        self.home = (tmp_path / "install home").resolve()
        self.state = tmp_path / "stub-state"
        self.state.mkdir()
        self.env = dict(env, STUB_DIR=str(self.state))
        (self.home / "bin").mkdir(parents=True)
        (self.home / "libexec").mkdir()
        for name in ["lean-beam", "lean-beam-mcp", "lean-beam-search"]:
            shutil.copy2(scripts / name, self.home / "bin" / name)
        for name in ["beam-cli", "lean-beam-mcp"]:
            self.stub(self.home / "libexec" / name)

    @staticmethod
    def stub(path):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(STUB)
        path.chmod(0o755)

    def replay(self, *, stdout=b"", stderr=b""):
        (self.state / "stdout.bin").write_bytes(stdout)
        (self.state / "stderr.bin").write_bytes(stderr)

    def run(self, program, *arguments, input=b"", env=None):
        return subprocess.run(
            [str(program), *arguments],
            input=input,
            capture_output=True,
            cwd=self.state,
            env=dict(self.env, **(env or {})),
            timeout=15,
        )

    def invocations(self):
        records = self.state / "records"
        return [Invocation(path) for path in sorted(records.iterdir())] if records.exists() else []


@pytest.fixture
def scratch(tmp_path, execution_env, pytestconfig):
    return Scratch(tmp_path, pytestconfig.rootpath / "scripts", execution_env)


@pytest.fixture
def search(scratch):
    """The search helper over a recording `bin/lean-beam`, so the mapping is observed directly."""
    Scratch.stub(scratch.home / "bin" / "lean-beam")
    return scratch


def only(scratch):
    (invocation,) = scratch.invocations()
    return invocation


@pytest.mark.parametrize("status", [0, 1, 2, 3, 130])
def test_wrapper_passes_status_streams_argv_and_stdin_through(scratch, status):
    scratch.replay(stdout=STDOUT, stderr=STDERR)
    stdin = b"in\xff\x00put\n"
    result = scratch.run(scratch.home / "bin/lean-beam", *ARGUMENTS, input=stdin, env={"STUB_EXIT": str(status)})
    assert (result.returncode, result.stdout, result.stderr) == (status, STDOUT, STDERR)
    invocation = only(scratch)
    assert invocation.argv0 == str(scratch.home / "libexec/beam-cli")
    assert invocation.argv == ARGUMENTS
    assert invocation.stdin == stdin
    assert invocation.wrapper_path == str(scratch.home / "bin/lean-beam")


def test_mcp_wrapper_passes_status_streams_argv_and_stdin_through(scratch):
    scratch.replay(stdout=STDOUT, stderr=STDERR)
    stdin = b'{"jsonrpc":"2.0"}\n'
    result = scratch.run(scratch.home / "bin/lean-beam-mcp", *ARGUMENTS, input=stdin, env={"STUB_EXIT": "3"})
    assert (result.returncode, result.stdout, result.stderr) == (3, STDOUT, STDERR)
    invocation = only(scratch)
    assert invocation.argv0 == str(scratch.home / "libexec/lean-beam-mcp")
    assert invocation.argv == ARGUMENTS
    assert invocation.stdin == stdin
    assert invocation.wrapper_path == str(scratch.home / "bin/lean-beam-mcp")


@pytest.fixture
def no_readlink_f(tmp_path, execution_env):
    """A PATH whose `readlink` fails on `-f` (as on a host without it) and logs every call."""
    real = shutil.which("readlink", path=execution_env["PATH"])
    assert real is not None, "host has no readlink"
    shim = tmp_path / "readlink-shim"
    shim.mkdir()
    log = tmp_path / "readlink-calls"
    program = shim / "readlink"
    program.write_text(
        f'#!/bin/sh\nprintf \'%s\\n\' "$*" >> "{log}"\nfor a in "$@"; do [ "$a" = -f ] && exit 64; done\n'
        f'exec "{real}" "$@"\n'
    )
    program.chmod(0o755)
    yield {"PATH": str(shim) + os.pathsep + execution_env["PATH"]}, log


@pytest.mark.parametrize("launcher", ["lean-beam", "lean-beam-mcp"])
@pytest.mark.parametrize("chain", ["absolute-link", "relative-chain"])
def test_symlinked_launcher_runs_its_own_installations_companion_without_readlink_f(
    scratch, tmp_path, no_readlink_f, launcher, chain
):
    env, calls = no_readlink_f
    script = scratch.home / "bin" / launcher
    links = tmp_path / "elsewhere"
    links.mkdir()
    if chain == "absolute-link":
        entry = links / "absolute"
        entry.symlink_to(script)
    else:
        (links / "first").symlink_to(os.path.relpath(script, links))
        entry = links / "second"
        entry.symlink_to("first")
    companion = "beam-cli" if launcher == "lean-beam" else "lean-beam-mcp"
    result = scratch.run(entry, "arg one", env=env)
    assert (result.returncode, result.stderr) == (0, b"")
    invocation = only(scratch)
    assert invocation.argv0 == str(scratch.home / "libexec" / companion)
    assert invocation.argv == ["arg one"]
    assert invocation.wrapper_path == str(script)
    recorded = calls.read_text().splitlines()
    assert recorded and all(call != "-f" and "-f" not in call.split() for call in recorded), recorded


def test_companion_is_fixed_by_the_installation_not_by_a_checkout_build_or_beam_home(scratch, tmp_path):
    Scratch.stub(scratch.home / ".lake/build/bin/beam-cli")
    decoy = tmp_path / "decoy home"
    for name in ["bin/lean-beam", "libexec/beam-cli", ".lake/build/bin/beam-cli"]:
        Scratch.stub(decoy / name)
    result = scratch.run(scratch.home / "bin/lean-beam", "status", env={"BEAM_HOME": str(decoy)})
    assert result.returncode == 0, result
    invocation = only(scratch)
    assert invocation.argv0 == str(scratch.home / "libexec/beam-cli")
    # The ambient value reaches the companion untouched; selecting the companion is not its use.
    assert invocation.beam_home == str(decoy)


# Each row: the subcommand's arguments, then the lean-beam arguments it must map to.
SEARCH_MAPPINGS = {
    "mint": (
        ["mint", "dir/A.lean", "3", "4", "5", "#check Nat", "tail"],
        ["run-at-handle", "dir/A.lean", "3", "4", "5", "#check Nat", "tail"],
    ),
    "branch": (["branch", "dir/A.lean", "simp", "a b"], ["run-with", "dir/A.lean", "-", "simp", "a b"]),
    "linear": (["linear", "dir/A.lean", "simp", "a b"], ["run-with-linear", "dir/A.lean", "-", "simp", "a b"]),
    "release": (["release", "dir/A.lean"], ["release", "dir/A.lean", "-"]),
}
SEARCH_PREFIXES = {"no-prefix": [], "root": ["--root", "a root/dir"], "two-options": ["--root", "r", "--pretty"]}


@pytest.mark.parametrize("prefix", SEARCH_PREFIXES.values(), ids=SEARCH_PREFIXES)
@pytest.mark.parametrize("subcommand", SEARCH_MAPPINGS)
def test_search_subcommand_maps_to_exactly_one_lean_beam_call(search, subcommand, prefix):
    arguments, mapped = SEARCH_MAPPINGS[subcommand]
    search.replay(stdout=STDOUT, stderr=STDERR)
    result = search.run(
        search.home / "bin/lean-beam-search", *prefix, *arguments, input=b'{"handle":"h"}\n', env={"STUB_EXIT": "3"}
    )
    assert (result.returncode, result.stdout, result.stderr) == (3, STDOUT, STDERR)
    invocation = only(search)
    assert invocation.argv0 == str(search.home / "bin/lean-beam")
    assert invocation.argv == [*prefix, *mapped]
    assert invocation.stdin == b'{"handle":"h"}\n'


@pytest.mark.parametrize(
    "arguments",
    [
        [],
        ["--root", "r"],
        ["unknown", "dir/A.lean"],
        ["mint", "A.lean", "1", "2", "3"],
        ["branch", "A.lean"],
        ["linear", "A.lean"],
        ["playout", "A.lean"],
        ["release"],
        ["release", "A.lean", "extra"],
    ],
    ids=lambda arguments: " ".join(arguments) or "no-arguments",
)
def test_search_usage_errors_fail_without_invoking_lean_beam(search, arguments):
    result = search.run(search.home / "bin/lean-beam-search", *arguments)
    assert result.returncode == 1 and result.stdout == b"", result
    assert result.stderr.startswith(b"usage:\n  lean-beam-search [lean-beam opts...] mint "), result.stderr
    assert search.invocations() == []


def test_symlinked_search_helper_resolves_its_own_installations_lean_beam(search, tmp_path):
    link = tmp_path / "elsewhere" / "search"
    link.parent.mkdir()
    link.symlink_to(search.home / "bin/lean-beam-search")
    result = search.run(link, "--root", "r", "release", "A.lean")
    assert result.returncode == 0, result
    invocation = only(search)
    assert invocation.argv0 == str(search.home / "bin/lean-beam")
    assert invocation.argv == ["--root", "r", "release", "A.lean", "-"]


def test_search_falls_back_to_the_checkout_wrapper_without_an_installed_one(search):
    (search.home / "bin/lean-beam").unlink()
    Scratch.stub(search.home / "scripts/lean-beam")
    result = search.run(search.home / "bin/lean-beam-search", "release", "A.lean")
    assert result.returncode == 0, result
    assert only(search).argv0 == str(search.home / "scripts/lean-beam")


@pytest.mark.parametrize("prefix", [[], ["--root", "r"]], ids=["no-prefix", "root"])
def test_playout_feeds_each_steps_stdout_into_the_next_step(search, prefix):
    result = search.run(
        search.home / "bin/lean-beam-search",
        *prefix,
        "playout",
        "A.lean",
        "s1",
        "two words",
        "s3",
        input=b"start\n",
        env={"STUB_ECHO": "1"},
    )
    assert (result.returncode, result.stdout, result.stderr) == (0, b"start>s1>two words>s3\n", b"")
    invocations = search.invocations()
    assert [invocation.argv for invocation in invocations] == [
        [*prefix, "run-with-linear", "A.lean", "-", step] for step in ["s1", "two words", "s3"]
    ]
    assert [invocation.stdin for invocation in invocations] == [b"start\n", b"start>s1\n", b"start>s1>two words\n"]


def test_playout_stops_at_a_failing_step_with_its_status(search):
    result = search.run(
        search.home / "bin/lean-beam-search",
        "playout",
        "A.lean",
        "s1",
        "s2",
        "s3",
        input=b"start\n",
        env={"STUB_ECHO": "1", "STUB_EXIT": "3", "STUB_EXIT_ON": "s2"},
    )
    assert (result.returncode, result.stdout) == (3, b"")
    assert [invocation.argv[-1] for invocation in search.invocations()] == ["s1", "s2"]
