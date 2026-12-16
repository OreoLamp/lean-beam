# Testing

Test suites, fixtures, and qualification commands for this repository. Run the focused suite for
your change before finishing (see [AGENTS.md](../AGENTS.md#working-safely)); for test-design
principles and Beam's repository risk checklist, see
[QUALITY_AND_REVIEW.md](QUALITY_AND_REVIEW.md#writing-tests).

This document maps suites, entry points, fixtures and CI. It does not list cases: each case's
contract lives in its test's docstring, and `beam-test list` names every case of both engines that runs on the
host's platform.

## Choosing a Suite

Choose a suite by the behavior being changed. Iterate with the focused command, and run the
qualification command when a broader local signal is useful. The [CI map](#ci-map) lists the suites
run by each job.

Run `python3 scripts/beam-test.py <suite>`. The stdlib-only launcher selects its own checkout and
clears inherited uv project selectors and shell and Python startup hooks before it invokes
`uv run beam-test`. With ordinary project settings, `uv run beam-test <suite>` from the checkout also
works. Name several suites to run them in one invocation, such as
`python3 scripts/beam-test.py unit fast`.

A suite is a selection over [case levels and needs](#cases-levels-and-needs), not a list of cases:

| Suite | Coverage |
| --- | --- |
| `unit` | `pure` and `inprocess` cases of both engines that declare no needs, plus the cheap static lint checks. |
| `fast` | `pure` through `installed` cases with their needs (including the `lsp.` cases on a real Lean server), the Markdown check, and the frozen `tests/fenced` modules and handle executables. |
| `slow` | `multitoolchain` cases and the frozen installer publication and lock scripts. |
| `install` | Installer and runtime layout qualification (frozen). |
| `maintainer` | macOS workflow drivers. |
| `lint` | Every `uv run lint` check, read-only. |
| `all` | `fast` and `slow`; `fast` selects every `unit` case. |
| `list` | Every case of both engines that runs on this platform, as JSON lines on stdout (progress goes to stderr): engine, ID, level, needs and any known bug. |

`-k EXPRESSION` narrows both engines with one pytest `-k` expression, matched against pytest test
names, Lean case IDs and step names alike (identifiers are case-insensitive substrings),
`-x` stops pytest at its first failure, `-v` and `--durations N` adjust pytest's report,
`--jobs N` splits N processes between Lean engines and pytest-xdist workers, half each but no
more engines than selected Lean cases, and at least one pytest process (each suite prints its
split), and
`--forbid-host-skips` (CI) fails the run for any host skip, including those the frozen and retiring
scripts would otherwise only print. Without `--jobs`, a suite without needs (`unit`) runs one
process per CPU, at most one per GiB of available memory; a suite with needs runs one, because a
known product race (a cancelled request that still gets its result) fails some parallel runs.

A run has fixed phases. The suite's lint checks run alongside phase 1: SDK admission, one
`lake build` of what the selected levels and needs require (`beam-test-engine` and `beam-test-peer`;
for a selection with needs, also the `beamTestProducts` group and the modules that documents a Lean
worker opens import; and each selected step's own targets), then, for a selection with needs, both
engines' listings of the selected cases and a check of only the needs those cases declare. Runs on
one checkout take that build one at a time, behind `.lake/beam-test.lock`, since Lake locks only
its configuration; a run that has to wait for it says so. The lock covers builds, not phase 2: after
a source edit, another run's phase 1, like a build you start outside `beam-test`, can replace
`.olean` files and the plugin under a run still in phase 2. Phase 2 runs `beam-test-engine`, pytest and the suite's other steps concurrently. Each
command runs in its own process group under a deadline (15 minutes; one hour for builds and the
installer suite); a hang ends as a labelled failure with its output tail. The summary is built
from both engines' per-case records: counts by engine and level, then each failure, host skip and
known bug. Around the whole run the runner snapshots the checkout's Git status and `.beam/`, the
host's real Beam locations (install root, command wrappers, home `.beam/`, installed client skills)
and the toolchain names in the Elan store that cases reach, and fails the run if any changed, including an entry
that left `git status`. It is a backstop, not a sandbox: it does not see writes inside ignored
directories such as `.lake/`, further edits to a file that
was already dirty, changes inside an Elan toolchain, or the Lake cache. Each suite's pytest session
has its own scratch, since pytest clears it first. A failed run, including one that only its
summary fails (`--forbid-host-skips`, a missing record), keeps its scratch without the shared
installations a rerun makes again (each test's own scratch and any failed build stay), and prints
its path and size. An interrupt
(Ctrl-C) interrupts every running command's process group (so pytest tears down its fixtures),
kills what has not exited within 10 seconds, starts nothing further, prints the summary of what
finished, and exits 130.

| Change | While iterating | Qualification command |
| --- | --- | --- |
| Plugin requests, positions, cancellation, or handles | `python3 scripts/beam-test.py fast -k lsp.` | `python3 scripts/beam-test.py all` |
| Broker protocol, streams, barriers, or MCP projection | `python3 scripts/beam-test.py fast -k broker.` | `python3 scripts/beam-test.py all` |
| MCP framing, dispatch or workspace routing | `python3 scripts/beam-test.py unit fast -k mcp` | `python3 scripts/beam-test.py all` |
| Save replay | `python3 scripts/beam-test.py slow -k save_replay` | `python3 scripts/beam-test.py all` |
| Wrapper or installation lookup | `python3 scripts/beam-test.py fast slow` | `python3 scripts/beam-test.py all` |
| Installer or runtime layout | `python3 scripts/beam-test.py install` | `python3 scripts/beam-test.py all install` |
| A bundled distribution for any release or nightly SDK | — | `python3 tests/test-native-toolchain.py /path/to/SDK` |
| Standalone admission for a particular Lean version | — | `bash tests/test-beam-toolchain-compat.sh TOOLCHAIN` |
| Maintainer workflow helpers | `python3 scripts/beam-test.py maintainer` | `python3 scripts/beam-test.py all maintainer` |
| Shell scripts | `uv run lint --check shell` | `uv run beam-test lint` |
| Test structure and harness ownership | `uv run lint --check lean-tests python-tests` | `uv run beam-test lint` |

These workflows require IPv4 loopback. Run scratch lives under `/tmp` by default; select a
disk-backed parent for a cold build on hosts with a small `/tmp` with
`BEAM_TEST_TMP_ROOT=/var/tmp python3 scripts/beam-test.py slow`.

A new compiler version should be an input to an existing qualification command, not another runner
with its own checkout, cleanup, and reporting behavior.

## Suites and Entry Points

### Cases, levels and needs

Both engines share one case model ([Case.lean](../tests/lean/BeamTest/Case.lean),
[cases.py](../tests/beam_test/cases.py)). A case's **level** says what the run must provide:

| Level | The case may | Lean | pytest |
| --- | --- | --- | --- |
| `pure` | compute only: codecs, parsing, policy and decisions | `@[beam_case pure …]` | — |
| `inprocess` | use state, owned files and threads in the test process; a Lean case that declares `needs "lean-worker"` may also start a real Lean worker | `@[beam_case inprocess …]` | the default |
| `process` | start processes, including checkout build products and fixture executables | `@[beam_case process …]` | requests `spawn` or `products` |
| `installed` | run the checkout build staged as an installation | — | requests `installation` (or a fixture built on it) |
| `multitoolchain` | run a two-toolchain installation | — | requests `toolchains` |

A pytest level is derived from the fixtures a test requests, transitively, so it cannot drift from
what the test does: the `guards` plugin fails an `inprocess` test that starts a process, and the
Lean fixture helpers refuse a case whose level or needs do not cover the product it reaches.

**Needs** are host prerequisites from the closed table in
[prerequisites.py](../tests/beam_test/prerequisites.py). A Lean case declares them as
`needs "unprivileged"`; a pytest test requests the need's fixture (`unprivileged`,
`filesystem_root_discovery`, …). The runner checks the run-level needs that the selected cases
declare, once per suite, and reports each case that needs an unavailable one as `host-skip` with
the reason; `loopback` and `lean-worker` are required, so a run that selects a case needing either
fails without it. An in-case need is observed by the case itself, which calls `hostSkip need
reason` (Lean) or the need fixture's `skip(reason)` (pytest). **Platforms** are declared with `on`
(`on posix` in Lean, `@pytest.mark.on("posix")` in pytest); other platforms neither run nor report
the case. A **known bug** names its Track 2 ID and text its failure contains (`bug "R25" "stale
trace"`, `@pytest.mark.known_bug("R25", "stale trace")`): the case must fail with that text, in its
call for pytest. The match is made on the failure itself, and the known bug must be the case's
only failure: a cleanup that also failed (reported by `finishWithIssues` in Lean, added as an
exception note by `run_cleanup` in pytest) makes it a `fail`. Failing any other way is a `fail`,
and once it passes, the run fails until the marker is removed. A host skip must name a need the case declares. Nothing else may skip:
`uv run lint` bans `skip`, `skipif`, `xfail` and `importorskip`, and the `cases` plugin fails any
skip that happens anyway.

Every case produces one record (engine, ID, level, needs, outcome `pass`/`fail`/`host-skip`/
`known-bug`, detail, duration), and every selected case must produce exactly one: a Lean engine
process that leaves a case of its share without a record, or records one it was not given, fails
the run whatever its exit status, and so does a pytest session that collected a test it never
recorded, or, for a selection with needs, did not record each test the listing found (pytest
collects again when it runs; after `-x` stops it, the failure says so). A pytest record passes only with receipts for the test's call and teardown.
`beam-test list` prints the facts of every case this platform runs, without running any.

### Lean cases

Importable Lean test code lives under [tests/lean/BeamTest](../tests/lean/BeamTest) and is exposed
to Lake as the `BeamTest` library. A case module registers each check beside its definition with
`@[beam_case LEVEL "id" …clauses]`, a parameterized table with `@[beam_cases LEVEL …]`, or a
computed table with `@[beam_case_source LEVEL …]`; a registration of the wrong type fails the build.
`uv run lint` generates [Cases.lean](../tests/lean/BeamTest/Cases.lean), which imports every
registering module, and `uv run lint --check` fails while it is stale.
[Engine.lean](../tests/lean/BeamTest/Engine.lean) builds the single binary `beam-test-engine`:
it validates IDs, selects by `--level`, `--needs` (cases whose needs are among those given),
`--cases FILE` (exact IDs; how `beam-test` passes each engine its share) or `--filter SUBSTRING`
(direct use) and platform, reports cases that need an `--unavailable` need (a JSON object from need
to reason) as host skips, prints
`start`/outcome lines, and writes JSON records to `--report`. Cases start `lean` and `lake` from
`--sdk`, which the runner sets to the SDK it admitted and built with; without it (a direct
invocation), from the SDK Elan selects for the checkout. The engine runs its cases one at a time;
the runner lists the selection once and deals it round-robin to its share of `--jobs` engines,
`lean.0` onward, each with its own scratch and report. They are processes rather than threads
in one engine: Lean commits a 1 GB stack per thread, and once adjacent stacks outgrow RAM plus
swap the kernel refuses the engine's `fork`, so cases could no longer start Lean or Lake. When an
engine stops before finishing (a hang past the step deadline, or a panic), the runner reports the
case it was running as failed and counts its selected cases that never ran.

Assertions come from [Assert.lean](../tests/lean/BeamTest/Assert.lean): `require label condition`,
`requireEq`, `requireSome`, `requireErr`, the JSON and broker response forms, and
`requireFailure label needle action` for an action that must fail for a stated reason. Scratch,
fixture executables, the plugin path, bounded waits, and LSP frame parsing come from
[Fixture.lean](../tests/lean/BeamTest/Fixture.lean). Cases reach product internals only through the
`Internal` declarations the product exposes (for example `Beam.Mcp.Server.Internal`), never
through Lean's private-name API.

For focused execution, run the suite with `-k`: `python3 scripts/beam-test.py unit -k
broker.transport.buffered-framing`. The engine refuses an ambient `BEAM_SESSION_ROOT` when it runs
anything beyond `pure` cases: each case places its sessions under its own scratch root.

Model proofs and negative elaboration checks run at build time through their existing targets
and dependencies.

### Python cases

[tests/py](../tests/py) holds the pytest engine; each module's docstring states the contract it
owns. Fixtures come from the harness plugins: `spawn` (the process launcher), `products`
(checkout build products), `installation` (the checkout build staged once per run, behind a lock so
parallel pytest-xdist workers share it), `toolchains` (the two-toolchain installation and its private SDK
store), `installed_runtime` / `w_project` / `second_installation` (projects and copies on the staged
installation), `execution_env` (an owned child environment), `failure_evidence`, and one fixture per
need. Installed modules start real owners, daemons and backends and assert process facts only:
liveness, exit statuses, and descriptor bytes. When its share of `--jobs` is above 1, the runner
starts pytest with that many xdist workers (`--dist load`). Each worker keeps its own leak and descriptor checks, and
only the controller writes records, so a test whose worker crashed is still recorded as failed.

[tests/fenced](../tests/fenced) holds modules frozen until their Track 3 decisions. They run only as
the `fenced.pytest` step of the runner's removal-only `FROZEN` block, with their own configuration,
and import only `beam_test.legacy`.

### LSP cases

The `lsp.` cases start one `lean --server` with the Beam plugin each, through
[TestHarness.lean](../tests/lean/BeamTest/TestHarness.lean)'s `withLeanServer`, which sets the
server's `LEAN_PATH` to the checkout's build output and starts it from that directory, outside any
Lake workspace: these cases test the plugin, so file workers resolve imports from `LEAN_PATH` and
never run a Lake build (the broker's worker cases own the Lake path). Method-isolated request families live under
[Requests](../tests/lean/BeamTest/LSP/Requests); pending-request scenarios in
[PendingTest.lean](../tests/lean/BeamTest/LSP/Scenario/PendingTest.lean) hold a document's
elaboration with a [Gate](../tests/lean/BeamTest/LSP/Gate.lean) (a start receipt and an explicit
release) instead of sleeping. Every `tests/interactive/<stem>.lean` replays against
`expected/<stem>.out` as `lsp.interactive.<stem>`, discovered at run time. The handle API and the
`handle*.scn` scenarios stay frozen until `T3-3` decides them (D5 F1); they run as `FROZEN` steps of
`fast`, with the admitted SDK first on `PATH` and the same `LEAN_PATH`. Workload measurements (`beam-lsp-bench`) belong to no suite.

### Standalone entry points

These run outside the runner's steps, under system `python3` or `bash`:

- **Installer:** [tests/test-beam-install.sh](../tests/test-beam-install.sh) runs the shell
  publication and lock checks ([test-install-publication.sh](../tests/test-install-publication.sh),
  [test-install-lock.sh](../tests/test-install-lock.sh)), which Slow also runs, and the Python checks
  [test-install-summary.py](../tests/test-install-summary.py),
  [test-client-doctor-installed.py](../tests/test-client-doctor-installed.py),
  [test-installation-construction-native.py](../tests/test-installation-construction-native.py) and
  [installed-mcp-smoke.py](../tests/lib/installed-mcp-smoke.py) against real installer output. It
  also runs one real `prune` of the generation a reinstall replaced.
- **Toolchain compatibility:** [tests/test-beam-toolchain-compat.sh](../tests/test-beam-toolchain-compat.sh)
  `<toolchain>` qualifies one bundle lane at a time, with
  [test-save-trace-format.py](../tests/test-save-trace-format.py) decoding the broker-written trace
  with the target's Lake. Raise `BEAM_TOOLCHAIN_COMPAT_TIMEOUT` from its default 600 seconds if
  bundle installation stalls; set `BEAM_TOOLCHAIN_COMPAT_KEEP_TMP_ON_FAILURE=1` to keep the fake
  roots after a failure.
- **Native qualification:** [tests/test-native-toolchain.py](../tests/test-native-toolchain.py),
  with [test-native-pid-sharing.py](../tests/test-native-pid-sharing.py),
  [test-native-provenance.py](../tests/test-native-provenance.py) and
  [bundled-mcp-lifetime.py](../tests/lib/bundled-mcp-lifetime.py); see
  [Native Toolchain Qualification](#native-toolchain-qualification).
- **Stage0 qualification:** [tests/test-stage0-toolchain.sh](../tests/test-stage0-toolchain.sh); see
  [CUSTOM_TOOLCHAINS.md](CUSTOM_TOOLCHAINS.md).
- **Platform tooling:** [tests/test-macos-platform.sh](../tests/test-macos-platform.sh) (combined
  macOS job).
- **Maintainer:** see [Maintainer Surface](#maintainer-surface).

The shell helpers under [tests/lib](../tests/lib) serve only these standalone suites. They and the
retiring Python scripts reach the harness only through
[legacy.py](../tests/beam_test/legacy.py), which is deleted part by part with its last caller.

### Persistent test installations

The pytest engine stages its own installations: `installation` once per run, and `toolchains` (for
`slow`) with the checkout's build for the repository toolchain and, for the save-project
toolchain, the build kept incrementally in `<scratch root>/beam-test-toolchain-cache/<toolchain>`
(about 360 MB, safe to delete; a cold build takes about 50 s). Runs share that cache under its own
lock, and a reboot that clears a tmpfs scratch root evicts it. Neither runs the installer or Beam's target construction; real construction and
qualification of each target belong to the `install` suite.

## Test Environments

[env.py](../tests/beam_test/env.py) is the only harness module that reads the host environment. A
child never inherits it wholesale: `case_environment(root, owned)` keeps an allowlist of host
variables (OS essentials and tool discovery), adds a home, temporary, client and Lake cache
directories under the case's root and the selected SDK store, then applies the case's explicit
settings, where `None` removes a variable. `build_environment` also keeps the host's compiler,
linker and platform SDK selection and `LEAN_NUM_THREADS`. Anything else a developer has set, such
as `BEAM_SESSION_ROOT`, `LEAN_PATH` or a client home, cannot reach a child unless the case passes
it. Git fixture processes clear inherited repository selectors, user config, templates and hooks.
An MCP `Client` takes the complete child environment; build it with `case_environment`.

The launcher drops shell, Python and uv startup injection before uv starts, and the harness
rejects optimized Python, which removes test assertions. [processes.py](../tests/beam_test/processes.py)
is the only module that starts processes: `run` captures output in files and returns bounded tails,
kills the whole tree on timeout or interruption, and on POSIX fails a successful leader whose
process group outlives it (`reset_signals` gives a child default `SIGINT`/`SIGTERM`/`SIGHUP`); `Owned`
is a started child whose tree closing kills. A descendant in its own session, as Beam daemons
start, is outside the group and belongs to the case.

The installer suite and its publication and lock scripts create their temporary trees under
`/tmp`. Where `/tmp` is a small tmpfs, set `BEAM_TEST_TMP_ROOT` to an existing absolute directory
outside any Git checkout, for example
`BEAM_TEST_TMP_ROOT=/var/tmp python3 scripts/beam-test.py install`. On a host with little memory,
Lake can fail with `ENOMEM` while it starts Lean compiler processes for Slow's second toolchain.
The policy passes `LEAN_NUM_THREADS` through, so `LEAN_NUM_THREADS=4 python3 scripts/beam-test.py slow`
limits that parallelism. The cleanup
guards in [tmp-guards.sh](../tests/lib/tmp-guards.sh) accept only that root's owned
trees registered at allocation. Missing Elan SDKs cause the install and slow fixture seeding
steps to report the required selector. A host skip names the case and its need; CI passes
`--forbid-host-skips`, which the runner hands to every command it starts; run directly, the frozen
Bash suites refuse host skips under `CI`.

The installer, `toolchains`, and compatibility fixtures seed fake `ELAN_HOME` stores with symlinks to the
exact toolchains already present in the host Elan store. They require those SDKs by default and
report how to install a missing SDK. For the installer suite, set
`BEAM_INSTALL_TEST_PRESEED_ELAN=0` to exercise fresh Elan stores and explicitly allow toolchain
downloads. For slow or offline validation, pre-seed the host Elan store first:

```bash
. tests/lib/toolchain-registry.sh
beam_test_read_registry_entries validated-lean-toolchains |
  while IFS= read -r toolchain; do
    elan toolchain install "$toolchain"
  done

bash tests/test-beam-install.sh
```

The user-facing installer behavior, write locations, MCP registration paths, and toolchain options
are documented in [SETUP.md](SETUP.md).

## Race-Test Discipline

`lake build BeamModel` checks the independent specification library, including proofs for the
[exclusive close-save model](CLOSE_SAVE_MODEL.md). The explicit transition schedules run in `beam-test unit -k model.closing.`.
These checks validate the abstract model; the broker's runtime guarantees also require integration
tests.

For Beam concurrency tests (following
[QUALITY_AND_REVIEW.md](QUALITY_AND_REVIEW.md#writing-tests)):

- prefer request IDs, cancellation acknowledgements, wrapper progress text, registry files,
  non-empty response files, and Lean-side sentinel files over wall-clock sleeps (fixed sleeps are
  appropriate only when testing explicit elapsed-time behavior such as idle liveness);
- a test that fails only under `--jobs` or host load either waits on time where an event exists,
  so wait on the event, or has found a race to report; nothing retries;
- keep `document_progress` and readiness distinct: completed progress is part of the barrier
  contract for `sync`, `save`, and `close-save`, but on other wrapper requests it is a
  synchronization marker only.

## Writing LSP Regressions

For proof-execution regressions, compare speculative execution with ordinary Lean elaboration of
the same replacement. Assert the relevant effect as well as goal closure: the auxiliary-declaration
fixture's `fresh_aux` tactic checks an actual declaration-set difference, so a cached lemma cannot
hide a missing creation path. Keep ordinary Lean's own rejection cases as controls; for example,
`decide +kernel` rejects a goal containing free variables in both execution paths.

The source-context and artifact-lifetime invariants are documented beside the implementation in
[RunAt.lean](../Beam/LSP/RunAt.lean). For suggestion regressions
([SuggestionTest.lean](../tests/lean/BeamTest/LSP/Requests/RunAt/SuggestionTest.lean)):

- Test shifted ASCII input as well as multibyte document and probe text. Invalid offsets are not
  exclusively a Unicode problem.
- Inspect Lean's typed `TryThisInfo` edits with
  [SuggestionSupport.lean](../tests/lean/BeamTest/LSP/Requests/RunAt/SuggestionSupport.lean). Require
  valid UTF-8 boundaries, round trips through LSP's UTF-16 positions, and a range selecting the
  actual `exact?` source. Rendered suggestion text alone does not establish range correctness.
- Require new command suggestions and errors to survive a continuation from a handle whose
  command already emitted messages. A failed continuation must produce no successor handle;
  the original handle must remain usable for a separate branch.
- Check the real document's goals and disk source remain unchanged, and compare any newly
  published diagnostics with the initial diagnostics.

Require absence of captured panic output as well as success and closed goals: a suggestion
formatter panic can otherwise coexist with an apparently successful tactic result.

## Test Fixture Infrastructure

**Lean scratch.** Lean cases allocate scratch with `withScratchDir` or `withScratchProject` from
[Fixture.lean](../tests/lean/BeamTest/Fixture.lean). Each call creates an exclusive directory under
the engine's `--scratch` directory, which the runner owns, and removes it after the check, including
after a failed fixture copy or spawn. Only scratch that outlives one check (a template shared by
cases, or a held-elaboration gate) uses `createScratchDir` directly; the runner's scratch removes
it. A cleanup
failure is reported together with the check's own failure; `withFixtureCleanup` applies the same
rule to a runtime close or permission restore that a check opens itself. `withScratchProject`
passes a not-yet-created child for a fixture copy or a deliberately absent path. Broker fixture
children in [FixtureChild.lean](../tests/lean/BeamTest/Broker/FixtureChild.lean) can record the
owner's first confirmed exit, so a teardown check requires cleanup to settle the child before it
returns rather than observing the child itself.

**Shell scratch.** Installer tests keep filesystem side effects inside their fake homes and owned
temp roots. Use [install-fixtures.sh](../tests/lib/install-fixtures.sh) for installer-specific
fixtures and [tmp-guards.sh](../tests/lib/tmp-guards.sh) for generic cleanup guards. Allocate
deletable roots with `beam_test_mktemp_dir output_var prefix` in the shell that will clean them up.
The allocator registers each directory's identity in that shell. Use the same root with the
cleanup helpers, which also verify resolved parent paths when removing a descendant. Shell suites
read toolchain registries through [toolchain-registry.sh](../tests/lib/toolchain-registry.sh),
which matches the installer's parsing and stops on a read failure.

**Python resources.** The autouse `settled_resources` fixture from
[guards.py](../tests/beam_test/guards.py) fails a case that leaves a running process, an open
descriptor (Linux), a thread or a temporary file, and kills the leaked processes first so they cannot poison later cases. On Linux it adopts orphaned fixture
descendants so it can detect them after their original parent exits; elsewhere it also finds
orphans by the per-case `BEAM_TEST_CASE_MARKER` their environments inherit. Leftover processes get
a bounded settle, and those that already exited are reaped. A standalone pytest session that
changes the checkout or the host's real Beam locations fails, as a runner run does.

**Shared helpers.** Cases name the checkout as `beam_test.REPO_ROOT`, poll with `wait_until` from
[polling.py](../tests/beam_test/polling.py), and write stand-in commands with `write_stub_command`
from [scratch.py](../tests/beam_test/scratch.py): a Python body behind a POSIX `/bin/sh`
launcher or a Windows `.cmd`, never a shell script. Executable names come from `exe` in
[sdk.py](../tests/beam_test/sdk.py). The `python-tests` lint check gives each of these rules, the
environment reader and the process starter one owning module.

**Installed processes.** Staged cases request `installed_runtime` or `toolchains` from
[installation.py](../tests/beam_test/installation.py), which give each case its own CLI project
and MCP client on an admitted installation. A missing or incomplete installation fails the
requesting case with the admission's recovery message. The shared `foreground_owner` helper in
[installed_project.py](../tests/beam_test/installed_project.py) decodes the stdout readiness
receipt (at once, or when a case that holds `serve` before readiness calls `ready()`) and, on exit,
requires a ready owner to stop with exit 0, terminates one that never became ready, and requires
that the daemon and every process the owner started are gone; survivors are killed and the case
fails. `InstalledProject.cli_argv` always passes an explicit `--session-dir`. Cases that need a
built project copy the session's `w_project`, one `lake build` of `W_TEMPLATE`. [processes.py](../tests/beam_test/processes.py) identifies processes by
PID and creation time (through `psutil`) so a reused PID is never signalled. The session `second_installation`
fixture is a hard-linked copy of the staged installation. Save replay runs each project's Lake from
the installation target its `lean-toolchain` selects, never an ambient or Elan-resolved command, so
the SDK used to build Beam cannot choose the oracle.

**Strict JSON and bounded runs.** JSON-producing commands run through `run_json` in
[processes.py](../tests/beam_test/processes.py) (the retiring scripts reach it through
`legacy.py`). It decodes the complete stdout bytes strictly, before the bounded tails, and rejects
anything other than one JSON value. `run` captures stdout/stderr in files and reads at most the
final 1 MiB of each, so inherited writers cannot keep output collection waiting for EOF. This
bounds the returned strings, not disk usage. On timeout it kills its owned POSIX process group or
its Windows process tree through
[`taskkill /PID ... /T /F`](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/taskkill)
and raises with the partial output; [tests/lib/process_watchdog.py](../tests/lib/process_watchdog.py)
exposes the same run to shell callers and exits 124. A descendant in its own session stays outside
it.

**MCP client.** [mcp.py](../tests/beam_test/mcp.py) is a small stdio JSON-RPC client for the
process and installed cases. Use `Client` as a context manager, which kills whatever still runs, and
call `finish()` to verify an exchange: it closes stdin, requires a clean exit, every request
answered and read (except those it is told stay unanswered), and no stderr unless the client allows
it. `read_response` and `wait_for` end at their deadline or at stdout EOF with the client's context.
Responses are matched on their exact wire ID, read through
[PipeLineReader](../tests/beam_test/pipe_lines.py). Assert response text as literals, or read one
header value, `[section]` or version line with `field`, `section` and `version`; the text
envelope's grammar is owned by the Lean `mcp.render.*` cases.

**Failure evidence.** A case that keeps failure evidence requests `failure_evidence` from
[evidence.py](../tests/beam_test/evidence.py) and writes its packet into its own workspace. A failed
case keeps that workspace. With `--beam-evidence-root DIR` (the runner passes its
`BEAM_TEST_EVIDENCE_ROOT`, which CI sets), the packet is also copied into a new directory under it; nothing already there is
changed. A copy failure is printed and the case's
own failure stays its result.

Fast, Slow, and the combined macOS job upload `.beam/test-failures/` through the shared
[test-evidence action](../.github/actions/test-evidence/action.yml). Packets contain diagnostic data,
not SDK or compiled-artifact copies, and are retained for 14 days.

## Local Artifact Cache and CI Caching

Beam enables Lake's toolchain-scoped local artifact cache. Cached artifacts are restored into the
ordinary `.lake/build` layout because the wrapper, installer, and test harnesses consume those
paths directly. This lets task worktrees reuse unchanged compilation outputs without changing the
repository's runtime layout contract. For a genuinely cold Beam rebuild, point `LAKE_CACHE_DIR` at
a fresh temporary directory; Lake's `--no-cache` option controls remote package caches rather than
this explicit local package cache. Restricted automation that cannot write to the default cache
inside the elan toolchain can point `LAKE_CACHE_DIR` at a writable directory shared only by builds
using the same exact compiler. A fixed override also reaches subprocesses that select other
toolchains, so do not share it across versions. `LAKE_ARTIFACT_CACHE=false` does not override
the lakefile's setting, so builds of Beam's own sources under the test runner (its build phase,
`slow`'s secondary-toolchain build, installation construction) use Lake's default cache, as the
developer's builds do; an owned, empty cache would copy every artifact into the run's scratch. Test
cases instead get an owned, empty `LAKE_CACHE_DIR` with `LAKE_ARTIFACT_CACHE=false`: the
save/checkpoint regression suite uses separate fixture packages that do not enable the cache, so a
Lake replay cannot masquerade as a Beam-written artifact.

Lake may hard-link executables to its artifact cache. On macOS, dyld can identify that inode by its
cache path, so a raw cached frontend may fail to find its sibling `lib/lean` libraries. Construction
and native packaging copy executables into independent files before running them;
`installation.construction.stage-output` checks that boundary. Do not modify a cache-linked build
output in place.

The shared Lean CI setup caches Elan SDKs, Lake source packages, and uv dependencies. Slow jobs
also provision the SDK named by the save project.

## Native Toolchain Qualification

[tests/test-native-toolchain.py](../tests/test-native-toolchain.py) takes an SDK prefix and checks
build/install, relocation, provenance, installed CLI/MCP execution, module save/replay, native
consumers, and rejection of foreign or incomplete runtimes. Release and nightly CI use the same
assertions and reporting; see [release qualification](TOOLCHAIN_BUNDLING.md#release-qualification)
for the build integration contract.

The fixture installs and relocates the SDK into distinct paths containing spaces and Unicode,
then exercises CRLF sources, inferred project roots, save/replay, native consumers, and installed MCP.
The native build also checks `BeamTest.PathBoundaryTest` compile-time assertions for filesystem
roots, native separators, Unicode module names, and sibling-prefix rejection. The fast CLI tests
import those same assertions. It also runs the portable `beam-test-engine` groups by `--filter`.

Windows construction uses the configured native SDK headers. Before construction, relative
system-include and Clang-resource directories vary independently between two caller directories
(A → B → A); both native objects' dependency hashes must change for B and return for A.
Compiler header fixtures use junctions to the official headers without copying them. The Windows
runner must allow file symbolic-link creation; the native system-contract fixture does not replace file links
with ordinary copies or skip their no-follow assertions when that prerequisite is missing.

Every installed Windows entrypoint runs with only the relocated SDK's `bin` directory and Windows
`System32` on `PATH`. POSIX runtime checks retain traps for Elan and other provisioning commands.
Fixture creation invokes the captured Elan executable in a separate environment sharing the
fixture-owned `ELAN_HOME`. Selector, MCP, and helper-lifetime checks retain runtime isolation.
Owner shutdown attempts are bounded and preserve an existing scenario failure; the separate
helper-lifetime tests check descendant settlement.

Each invocation prints its unique temporary scratch directory. By default, the runner uses
`BEAM_TEST_TMP_ROOT` or the system temporary directory and removes its scratch on success.
Pass `--scratch` to choose a parent directory and retain scratch after a successful run.
The `qualification.json` file records SDK and Beam identity, source dirty status, platform,
and test options. The result starts as `running`, becomes `passed` or `failed` on completion, and
may remain `running` after interruption. Reports are published by atomic replacement. A failed
update preserves the previous complete record; failure to publish the final success report fails
the command. Failure-report I/O preserves the original test error.

Failed SDK probes retain earlier observations. Failure reports include the traceback and captured
subprocess timeout output; commands are printed as they run, and command failures include captured
stdout/stderr. Failed runs retain their scratch for diagnosis, and reruns create new directories.
Native CI jobs, including the combined macOS job, retain reports and owner/runtime logs on success
or failure, including `.beam` JSON records, without uploading SDK copies or build outputs.
[test-native-provenance.py](../tests/test-native-provenance.py) covers report failure paths alongside
construction provenance without downloading or building Lean; it requires CMake 3.21 or later.


## Nightly Qualification

[Lean Nightly](../.github/workflows/nightly.yml) runs daily, on relevant pull requests, and through
manual workflow dispatch on Linux. It selects and installs the latest published dated nightly once,
or accepts an explicit `leanprover/lean4-nightly:nightly-YYYY-MM-DD`, then invokes the native
qualification command above. Mutable aliases are rejected. Selection details are retained under
`.native-test/selection/`, including the dated tag before installation starts.

The workflow clears inherited `ELAN_TOOLCHAIN`, `LEAN_SYSROOT`, and `LAKE_CACHE_DIR` values and
leaves the repository's `lean-toolchain` and public toolchain registries unchanged. Keep the lane
advisory rather than a required branch-protection check: an upstream nightly regression can affect
otherwise unrelated Beam changes. A passing run qualifies that exact Beam revision and SDK;
it does not admit the SDK to stable support. Native release CI covers supported platforms;
nightly qualification remains one Linux job. Standalone installation and mixed-toolchain workspace
coverage stay in their existing suites.

To reproduce a run, use a dedicated checkout and the tag recorded by CI:

```bash
unset ELAN_TOOLCHAIN LEAN_SYSROOT LAKE_CACHE_DIR
elan toolchain install leanprover/lean4-nightly:nightly-2026-10-19
lean_prefix="$(elan run leanprover/lean4-nightly:nightly-2026-10-19 lean --print-prefix)"
python3 tests/test-native-toolchain.py "$lean_prefix" --crlf
```

## Installed MCP Smoke

The installed MCP smoke (`tests/lib/installed-mcp-smoke.py`, run by the installer and native suites;
its checks live in `tests/beam_test/installed_mcp_smoke.py`) bounds each request by its `--timeout` argument
(60 seconds by default) and completion by 30 seconds. The suites run it under
`tests/lib/process_watchdog.py`, with `BEAM_MCP_SMOKE_WATCHDOG_SECONDS` defaulting to 600 seconds;
this external watchdog covers stalls beyond those individual waits, including blocked I/O.

## Maintainer Surface

Run `python3 scripts/beam-test.py maintainer` for local workflow helpers:
[tests/test-ci-macos.py](../tests/test-ci-macos.py) and
[tests/test-macos-platform-driver.py](../tests/test-macos-platform-driver.py) check the macOS
workflow. Run it when the change touches the macOS workflow scripts.

## CI Map

This section describes the fork's current workflow.

The GitHub Actions repository variable `BEAM_FULL_MACOS_CI` selects the macOS layout for pull
requests, `main` pushes, and manual runs:

- Unset or `false`: one combined `macos-platform` job, alongside the parallel Linux jobs.
- `true`: the full Linux and macOS job matrices; the combined macOS job is skipped.

Use the default combined mode in `leanprover/lean-beam`. Enable full mode in forks where the full
macOS matrix is desired. Repository names and actors do not select the policy.

In combined mode, macOS is skipped only when a pull request's checked-out merge has the exact
base and head parents from its event, and every changed path is a regular, non-executable Markdown
file in `docs/`, `skills/lean-beam/`, or the root `README.md`, `CHANGELOG.md`, and `AGENTS.md`.
Additions and deletions are checked too; renaming source to Markdown still runs macOS. Unknown
paths, symlinks, mode changes, an empty change list, unavailable Git history, and invalid event
metadata retain exhaustive macOS coverage. Main pushes, manual runs, and full matrix mode always
retain their existing macOS coverage. All Linux checks, including fast-suite Markdown link and
skill-budget checks, still run for documentation changes.

The `toolchains` job exports this decision through [scripts/ci-macos.py](../scripts/ci-macos.py).
A failed job or missing decision also retains exhaustive combined macOS coverage. Its checkout uses
`fetch-depth: 2` to include both PR merge parents. Run
`python3 tests/test-ci-macos.py` for the Git history, path, rename, file-kind, and fallback cases.

The combined `macos-platform` job has two profiles. Verified product source PRs use the
representative `platform` profile. Main pushes, manual runs, CI/test-orchestration changes, build or
toolchain configuration changes, and uncertain classifications use the exhaustive `full` profile.
Ordinary Lean regression modules and LSP fixtures can accompany product changes without forcing
`full`. So can the fixed `PLATFORM_TEST_LEAVES` allowlist in `scripts/ci-macos.py`: these leaves
are already executed completely by the platform driver, Slow, or native qualification. Suite
scripts, test runners, build files, coverage configuration, and unknown tests still select `full`.
The helper-lifetime test also stays `full`: its native variant omits the source-only Git-dependency
cases. Full matrix mode remains exhaustive for PRs too.

| Family | macOS product PR (`platform`) | macOS `full` profile |
| --- | --- | --- |
| Native processes and filesystems | Native qualification owns portable filesystem/privacy, backend, transport, transaction/publication, prune-lock, manifest, staging, and lookup checks. [test-macos-platform.sh](../tests/test-macos-platform.sh) adds standalone CLI session lifecycle, installed entrypoints, and prune planning and refusal cases | Complete fast suite and native qualification |
| Lean plugin | The fast suite's `lsp.` cases and frozen handle steps | Complete fast suite |
| Wrapper and MCP lifecycle | All slow-suite scenarios | All slow-suite scenarios |
| Installation | The slow suite's pinned/saved-project two-toolchain staging and loading, focused shell publication checks, native staging and prune planning | Complete installer suite, including all validated SDKs, agent/configuration cases, independent cold rebuilds, construction/qualification failures, and one real prune |
| Native distribution and save | Complete pinned native installation/relocation qualification, including save/replay and installed CLI/MCP; slow save/checkpoint cases also run | Same qualification plus full fast and installer coverage |

Pure Lean unit/model matrices and the exhaustive installer permutations stay in every Linux PR
run and in macOS `full` runs. The representative profile reduces repeated cross-platform work;
it does not replace exhaustive macOS qualification for release preparation. Use a main/manual
run or the full fork matrix when that qualification is required.

The job shares Lean setup and incremental build outputs; each suite keeps its own temporary
projects and homes. Independent test steps continue after another test fails, while a failed step
still fails the job. The job has a 120-minute timeout.
In the representative profile, portable source checks run once through native qualification;
the supplemental driver keeps its three distinct standalone checks. Native qualification still
warms the ordinary build and verifies native/standalone isolation before installing and relocating
the SDK. Standalone Fast and native qualification remain self-contained, so the full profile
retains their overlapping checks.

Each layout runs shell lint once per operating system, separately from the slow suite. The `all`
suite also runs shell lint once alongside its product suites.

The runner reports elapsed time by step, with captured output for failed commands. The installer
leaf also prints its own phase timings. Treat these as phase-level observations.

The installer also labels each real two-target installation attempt: two independent cache-disabled
constructions, fixture-cache population, and the later build/qualification failure cases. These
times cover the installer invocation, including source builds and qualification. They are nested
inside the outer construction-test timing, so do not add both levels when calculating suite totals.
Use these phase boundaries to investigate repeated setup before changing cache or isolation policy.

Linux retains the separate parallel jobs and the exact toolchain compatibility matrix in both
modes. The combined macOS job runs toolchain qualification once at the repository-pinned Lean
version. Full mode runs the complete per-version macOS compatibility matrix.
The exhaustive installer suite still prebuilds every toolchain in `validated-lean-toolchains`.
Native toolchain jobs retain Linux x86_64/aarch64 and Windows coverage in both modes. Full mode
also runs native macOS x86_64/aarch64 jobs.

The Linux `toolchains` job runs [scripts/ci-toolchains.py](../scripts/ci-toolchains.py) to validate
the registries and publish the JSON array consumed by `beam-toolchain-compat`. Invalid, empty,
duplicate, or policy-inconsistent registries fail that job before a matrix is published. The helper
uses only Python's standard library and can be run locally with `python3 scripts/ci-toolchains.py`.
It writes one compact JSON array to stdout on success, or diagnostics to stderr with a nonzero exit
status on failure. Release selection remains a maintainer decision; this offline helper checks the
committed policy.

The variable belongs to the repository running the workflow. A fork-originated PR running in
`leanprover/lean-beam` therefore uses the upstream repository's setting. To enable full mode in a
fork and request a run for a branch, replace `OWNER/REPO` with that fork's repository:

```bash
gh variable set BEAM_FULL_MACOS_CI --repo OWNER/REPO --body true
gh workflow run ci.yml --repo OWNER/REPO --ref BRANCH
```

The current GitHub Actions workflow maps to the testing surfaces like this:

- `toolchains`: registry validation and compatibility-matrix generation as described above
- `macos-platform`: the combined macOS job described above
- `native-toolchain`: [tests/test-native-toolchain.py](../tests/test-native-toolchain.py), including
  the portable `broker.backend-process.`, `broker.workspace-output.`, and `broker.transport.`
  selections from `beam-test-engine` under a 30-second watchdog per group.
- `beam-fast`: `python3 scripts/beam-test.py fast`
- `beam-slow`: `python3 scripts/beam-test.py slow`
- `beam-install`: [tests/test-beam-install.sh](../tests/test-beam-install.sh)
- `beam-toolchain-compat`: [tests/test-beam-toolchain-compat.sh](../tests/test-beam-toolchain-compat.sh)
  `<toolchain>` for the latest stable point of each supported stable line plus the pinned RC before
  its stable release, on Linux and in full
  macOS mode. Combined macOS mode qualifies the repository-pinned version.
  Other RCs and superseded stable points qualify locally instead of receiving dedicated CI jobs.
- `shell-lint`: `python3 scripts/beam-test.py lint`, with uv-only setup

## Coverage Gaps

The main current gaps are:

- search-style LSP coverage is correctness-heavy, but not yet a larger benchmark-style workload with much deeper branching pressure
- Codex worktree-harness regressions are documented and runnable, but separate from the default
  product CI lanes
