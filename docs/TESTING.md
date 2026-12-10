# Testing

Test suites, fixtures, and qualification commands for this repository. Run the focused suite for
your change before finishing (see [AGENTS.md](../AGENTS.md#working-safely)); for test-design
principles and Beam's repository risk checklist, see
[QUALITY_AND_REVIEW.md](QUALITY_AND_REVIEW.md#writing-tests).

This document maps suites, entry points, fixtures and CI. It does not list cases: each case's
contract lives in its test's docstring, `beam-fast-test --list` names every Lean case, and
[tests/lsp-coverage](../tests/lsp-coverage) ties every registered LSP method to its cases.

## Choosing a Suite

Choose a suite by the behavior being changed. Iterate with the focused command, and run the
qualification command when a broader local signal is useful. [Suites and Entry
Points](#suites-and-entry-points) lists each suite's steps. The [CI map](#ci-map) lists the suites
run by each job.

Run `python3 scripts/beam-test.py <suite>`. The stdlib-only launcher selects its own checkout and
clears inherited uv project selectors and shell and Python startup hooks before it invokes
`uv run beam-test`. With ordinary project settings, `uv run beam-test <suite>` from the checkout also
works. Name several suites to run them in one invocation, such as
`python3 scripts/beam-test.py install slow`.
Checks shared by the selected suites run once, and the final summary covers all of them.

| Suite | Coverage |
| --- | --- |
| `unit` | Lean pure cases and Python unit cases. When `unit` is the only suite, use `-k`, `-q`, `-v`, `-x`, or `--durations N` to adjust the Python run. |
| `fast` | All four Lean selections, Python unit cases, checkout process checks, and same-compiler installed workflows. |
| `slow` | Multi-toolchain MCP and save workflows through a temporary installation. |
| `lsp` | Coverage metadata, interactive goldens, DSL scenarios, and programmatic scenarios. |
| `install` | Installer and runtime layout qualification. |
| `maintainer` | macOS workflow drivers, Codex harness, and defensive isolation. |
| `lint` | Read-only shell and Markdown checks. |
| `all` | All seven suites with shared checks executed once. Whenever `install` is selected, the installer owns its publication and lock checks. |

Failed prerequisites block their dependent steps. The other steps continue, and the final
summary names failures, blocked steps, and host skips.
Each step runs in its own process group under a deadline: 15 minutes by default, and one hour for
builds and the installer suite. A step fails if any member of its group is still running when
its leader exits; the runner kills those processes and names them. Processes that start their
own session, as Beam daemons do with `setsid`, are outside this check. Interrupting a run prints
the interrupted step's captured output and the summary of the finished steps, then exits 130.

The `unit` runner prints its five slowest Python cases. It also checks the `beam-fast-test` build
and runs its pure cases.

| Change | While iterating | Qualification command |
| --- | --- | --- |
| Plugin requests, positions, cancellation, or handles | `python3 scripts/beam-test.py lsp` | `python3 scripts/beam-test.py all` |
| Broker protocol, streams, barriers, or MCP projection | `python3 scripts/beam-test.py fast` | `python3 scripts/beam-test.py all` |
| MCP stdio lifecycle or workspace routing | `python3 tests/test-mcp-stdio.py --iterations 1 --restart-cycles 1 --timeout 60` | `python3 scripts/beam-test.py all` |
| Save replay | `pytest -m slow tests/py/test_save_replay.py` | `python3 scripts/beam-test.py all` |
| Wrapper or installation lookup | `python3 scripts/beam-test.py slow` | `python3 scripts/beam-test.py all` |
| Installer or runtime layout | `python3 scripts/beam-test.py install` | `python3 scripts/beam-test.py all` |
| A bundled distribution for any release or nightly SDK | — | `python3 tests/test-native-toolchain.py /path/to/SDK` |
| Standalone admission for a particular Lean version | — | `bash tests/test-beam-toolchain-compat.sh TOOLCHAIN` |
| Maintainer workflow helpers | `python3 scripts/beam-test.py maintainer` | `python3 scripts/beam-test.py all` |
| Shell scripts | `uv run lint --check shell` | `uv run beam-test lint` |
| Test structure: private access, scratch allocation, unregistered Lean modules, file-relative roots, shell stubs | `uv run lint --check lean-tests python-tests` | `uv run beam-test lint` |

The focused stdio script and `pytest -m slow` need `BEAM_TEST_INSTALLATION`; see
[Persistent test installations](#persistent-test-installations). A relative installation path is
resolved from the directory where you invoke the script. These workflows require IPv4 loopback and
an installation that contains the runtimes named by their fixtures. For risky installation or
wrapper validation, the defensive wrapper runs in a cloned checkout with fake homes. By default it
runs `python3 scripts/beam-test.py install slow` there; pass `-- <command...>` to run something else. The
clone and its nested scratch use `/tmp` by default. Select a disk-backed root for a cold build on
hosts with a small `/tmp`.

```bash
BEAM_TEST_TMP_ROOT=/var/tmp bash scripts/validate-defensive.sh
```

A new compiler version should be an input to an existing qualification command, not another runner
with its own checkout, cleanup, and reporting behavior.

## Suites and Entry Points

### Runner steps

| Suite | Steps, in order |
| --- | --- |
| Shared checks | `sdk.repo` (Unit, Fast, Slow, LSP); `sdk.fixture` (Slow); `loopback` (Fast, Slow); one `lint.<check>` per [`lint.CHECKS`](../tests/beam_test/lint.py) entry (Lint), with `lint.markdown` also in Fast and `lint.daemon-safety` and `lint.task-priority` also in Unit and Fast; `defensive-isolation` (Fast, Maintainer); `python.unit` (Unit, Fast) |
| `unit` | `unit.build` and `lean.pure`, when Fast is not also selected |
| `fast` | `fast.build`; `lean.pure`, `lean.runtime`, `lean.loopback`, `lean.worker`; `fast.stage`; `python.component`; `python.integration` |
| `slow` | `slow.install-publication` and `slow.install-lock` (only when `install` is not selected); `slow.build`; `slow.stage`; `python.slow`; `slow.mcp-stdio`; `slow.mcp-multi-toolchain` |
| `lsp` | `lsp.inventory`, `lsp.metadata`, `lsp.build`, then one step per `lsp.interactive.*`, `lsp.scenario.*` and `lsp.programmatic.*` case |
| `install` | `install` ([tests/test-beam-install.sh](../tests/test-beam-install.sh)) |
| `maintainer` | `maintainer.macos-profile`, `maintainer.macos-platform-driver` |

### Lean cases

Importable Lean test code lives under [tests/lean/BeamTest](../tests/lean/BeamTest) and is exposed
to Lake as the `BeamTest` library. The single test binary `beam-fast-test` has four selections,
which Fast runs before installation staging:

- `pure` evaluates pure case bodies: codecs, parsing, policy and decisions. They perform no
  subprocess or clock I/O.
- `runtime` covers in-process state, owned files, and controlled child processes without TCP
  loopback or a real Lean backend. It needs Python for the fake peer.
- `loopback` covers transports. Live daemon delivery cases also need the Lean plugin.
- `worker` uses in-process broker or MCP dispatch with a real Lean worker and plugin.

`--list` shows suite names and case IDs. `--suite NAME` runs one selection, `--filter PREFIX`
runs matching IDs across suites, and an invocation with no arguments runs every selection. The
runner prints `start <suite> <id>` and `pass <suite> <id>` receipts and reports failed case IDs
together. Standalone daemon fixtures bind port zero and publish their actual endpoint from the
daemon process.

A case module registers each check beside its definition with `@[beam_case SUITE "id"]`, and a
parameterized table with `@[beam_cases SUITE]` ([Case.lean](../tests/lean/BeamTest/Case.lean)); a
registration of the wrong type fails the build. [FastTest.lean](../tests/lean/BeamTest/FastTest.lean)
imports every case module directly (`uv run lint` enforces this), validates IDs, runs each suite
sorted by ID, and owns selection and reporting. Assertions come from
[Assert.lean](../tests/lean/BeamTest/Assert.lean): `require label condition`, `requireEq`,
`requireSome`, `requireErr`, the JSON and broker response forms, and
`requireFailure label needle action` for an action that must fail for a stated reason. Scratch, fixture executables, the plugin path, bounded waits, and LSP frame parsing come
from [Fixture.lean](../tests/lean/BeamTest/Fixture.lean). Cases reach product internals only through
the `Internal` declarations the product exposes (for example `Beam.Mcp.Server.Internal`), never
through Lean's private-name API.

For focused execution from the repository root, use the fixture-owned scratch paths described in
[Test Environments](#test-environments) and set `LEAN_ABORT_ON_PANIC=1` after applying the
environment policy, with `BEAM_SESSION_ROOT` unset: each case places its sessions under its own
scratch root, so `beam-fast-test` refuses a session root. Listing works with either variable set.

```sh
lake build beam-fast-test
python3 tests/lib/process_watchdog.py --timeout 60 -- env LEAN_ABORT_ON_PANIC=1 \
  .lake/build/bin/beam-fast-test --filter broker.transport.buffered-framing
```

Model proofs and negative elaboration checks run at build time through their existing targets
and dependencies.

### Python tiers

[tests/py](../tests/py) holds one `pytest` engine with four markers. Each component, integration
and slow module's docstring states the contract it owns and what lower tiers own instead.

| Marker | Step | Subject |
| --- | --- | --- |
| `unit` | `python.unit` | Harness helpers and Python-only logic, in process |
| `component` | `python.component` | Checkout build products and fixture executables |
| `integration` | `python.integration` | Fast's staged installation (`BEAM_TEST_INSTALLATION`, through the `installed_runtime` fixture) |
| `slow` | `python.slow` | Slow's staged two-toolchain installation |

Cases that need the installed layout without the integration tier use the session
`checkout_installation` fixture. In Fast, it is `fast.stage`'s installation, which the runner names
in `BEAM_TEST_STAGED_CHECKOUT` (and clears if staging failed, so the fixture stages its own). The
fixture fails if a named installation's executables differ from the checkout build. Cases that
need TCP request the `loopback` fixture. Installed modules start real owners, daemons and backends
and assert process facts only: liveness, exit statuses, and descriptor bytes. An empty
`component` or `integration` selection fails its step. A failure in either retains the Fast
workspace, including each case's `tmp_path`.

### LSP suite

[tests/lsp-coverage/check.py](../tests/lsp-coverage/check.py) validates the coverage registry before
the executable LSP tests run. The registry ties every method registered by
[Beam/LSP/Plugin.lean](../Beam/LSP/Plugin.lean) to concrete test pointers and required coverage
tags such as isolation, stale-edit, cancellation, handle lifecycle, and mixed concurrency.

The suite builds `beam-lsp-test` and `beam-lsp-scenario-test` once for the interactive goldens in
[tests/interactive](../tests/interactive) and the DSL scenarios in [tests/scenario](../tests/scenario).
The programmatic cases under [tests/lean/BeamTest/LSP](../tests/lean/BeamTest/LSP) run directly
through `lake env lean --run`; method-isolated request tests live under
[Requests](../tests/lean/BeamTest/LSP/Requests). [lsp_suite.py](../tests/beam_test/lsp_suite.py)
validates stdout from the suite's seeded search workload. The manual
[search-report script](../scripts/search-workload-report.sh) builds its executable on demand.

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
- **MCP stdio:** [tests/test-mcp-stdio.py](../tests/test-mcp-stdio.py), run by `slow.mcp-stdio` and
  `slow.mcp-multi-toolchain`; see [MCP Stdio Investigation](#mcp-stdio-investigation).
- **Platform tooling:** [tests/test-process-watchdog.py](../tests/test-process-watchdog.py) (Windows
  native job) and [tests/test-macos-platform.sh](../tests/test-macos-platform.sh) (combined macOS
  job).
- **Maintainer:** see [Maintainer Surface](#maintainer-surface).

The shell helpers under [tests/lib](../tests/lib) serve only these standalone suites.

### Persistent test installations

Focused stdio runs and `pytest -m slow` consume a complete installation through
`BEAM_TEST_INSTALLATION`. For a persistent fixture covering the repository and save-project
selectors, run the installer with test-owned destinations from the repository root.

```bash
fixture_root="$(mktemp -d)" &&
  BEAM_INSTALL_ROOT="$fixture_root/install" BEAM_BIN_HOME="$fixture_root/bin" \
    bash scripts/install-beam.sh --dont-ask \
      --toolchain "$(cat lean-toolchain)" \
      --toolchain "$(cat tests/save_olean_project/lean-toolchain)" &&
  export BEAM_TEST_INSTALLATION="$fixture_root/install/current" &&
  python3 tests/test-mcp-stdio.py --iterations 1 --restart-cycles 1 --timeout 60
```

`python3 scripts/beam-test.py slow` stages its own two-toolchain installation before invoking these
scripts. It does not run the installer or Beam's target construction: it stages the checkout's
build for the repository toolchain and, for the save-project toolchain, the build kept
incrementally in `.lake/slow-target-cache/<toolchain>` (about 360 MB, safe to delete). Real
construction and qualification of each target belong to the `install` suite.
For focused same-compiler checks, `uv run python -m beam_test.installation_fixture <DIR>` stages the
already built repository SDK artifacts. Fast's `fast.stage` uses the same staging helper.

## Test Environments

[The shared policy](../tests/beam_test/test_env.py) keeps tool discovery, the selected SDK store,
and compiler and linker inputs for construction. Ordinary runtime launches clear compiler
overrides and use fixture-owned home, client, temporary, and Lake cache paths. Client and
installer defaults follow the fixture home. The default wrapper case uses the project's
`.beam`; a case that exercises an external session root supplies its own path. Apply
case-specific environment settings after the policy, including any trace flags the case needs.
The slow and toolchain compatibility suites give Elan a fixture-owned store and reuse SDKs
already installed on the host when available.

The launcher suppresses shell startup hooks before starting Bash. The shared policy clears shell
and Python startup variables before launching children. For a focused Bash script, clear
`BASH_ENV` and `ENV` before invoking `bash` if the caller sets them.
For a direct system-Python runner, `python3 -E tests/test-mcp-stdio.py …` ignores Python startup
variables before importing the harness. Run the combined unit suite with `python3 scripts/beam-test.py unit`.
The Python test entrypoints reject optimized execution because it removes test assertions.
Owned environments carry `BEAM_TEST_ENV_ROOT`. A legacy Python runner applies its declared phase
at entry. Under an aggregate it allocates its root inside the aggregate's temporary directory.
Git fixture processes clear inherited repository selectors, user config, templates and hooks.
Explicit test settings are applied after that baseline. Pass `McpClient` only per-case
overrides in `extra_env`, not a copy of the caller's environment.

The installer suite and its publication and lock scripts create their temporary trees under
`/tmp`. Where `/tmp` is a small tmpfs, set `BEAM_TEST_TMP_ROOT` to an existing absolute directory
outside any Git checkout, for example
`BEAM_TEST_TMP_ROOT=/var/tmp python3 scripts/beam-test.py install`. On a host with little memory,
Lake can fail with `ENOMEM` while it starts Lean compiler processes for Slow's second toolchain.
The policy passes `LEAN_NUM_THREADS` through, so `LEAN_NUM_THREADS=4 python3 scripts/beam-test.py slow`
limits that parallelism. The cleanup
guards in [tmp-guards.sh](../tests/lib/tmp-guards.sh) accept only that root's owned
trees registered at allocation. Missing Elan SDKs cause the install and slow fixture seeding
steps to report the required selector. A host skip names the case and its prerequisite. Quiet
steps still print these records. CI and `BEAM_TEST_FORBID_HOST_SKIPS=1` reject them.

The installer, slow, and compatibility suites seed fake `ELAN_HOME` stores with symlinks to the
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
[exclusive close-save model](CLOSE_SAVE_MODEL.md). The explicit transition schedules run in `beam-fast-test --filter model.closing.`.
These checks validate the abstract model; the broker's runtime guarantees also require integration
tests.

For Beam concurrency tests (following
[QUALITY_AND_REVIEW.md](QUALITY_AND_REVIEW.md#writing-tests)):

- prefer request IDs, cancellation acknowledgements, wrapper progress text, registry files,
  non-empty response files, and Lean-side sentinel files over wall-clock sleeps (fixed sleeps are
  appropriate only when testing explicit elapsed-time behavior such as idle liveness);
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
`TMPDIR`, which the runner places inside its owned scratch, and removes it after the check,
including after a failed fixture copy or spawn. Only scratch that outlives one check (a template
shared by cases, or an LSP scenario directory) uses `createScratchDir` directly; its owner or the
runner's scratch removes it. A cleanup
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

**Python resources.** Collection fails for a case without a tier marker, and for a direct
`pytest.skip` call: a host premise skips through the `skip_on_host` (or `require_unprivileged`,
`require_host_tool`) fixture, which leaves a runner receipt, and a platform gate uses `skipif`. The
autouse `settled_resources` fixture fails a case that leaves a running process, an open
descriptor (Linux), a thread, a temporary file or an MCP client environment root, and kills the
leaked processes first so they cannot poison later cases. On Linux it adopts orphaned fixture
descendants so it can detect them after their original parent exits; elsewhere, non-unit cases also
find orphans by the per-case `BEAM_TEST_CASE_MARKER` their environments inherit. The non-unit tiers
give leftover processes a bounded settle, and those that already exited are reaped. A session that
adds paths to the checkout, including under ignored `.beam/`, fails. Fast and Unit run the unit
selection under a suite-owned pytest temporary base.

**Shared helpers.** Cases name the checkout as `beam_test.REPO_ROOT`, poll with `wait_until` from
[polling.py](../tests/beam_test/polling.py), and write stand-in commands with `write_stub_command`
from [fixture_files.py](../tests/beam_test/fixture_files.py): a Python body behind a POSIX `/bin/sh`
launcher or a Windows `.cmd`, never a shell script. The `python-tests` lint check enforces the
first and last.

**Installed processes.** Staged cases request `installed_runtime` or `multi_toolchain_runtime` from
[conftest.py](../tests/py/conftest.py). These fixtures admit an existing staged installation and
give each case its own CLI project and MCP client. A missing or incomplete installation fails the
requesting case with the admission's recovery message. The shared `foreground_owner` helper in
[installed_project.py](../tests/beam_test/installed_project.py) decodes the stdout readiness
receipt (at once, or when a case that holds `serve` before readiness calls `ready()`) and, on exit,
requires a ready owner to stop with exit 0, terminates one that never became ready, and requires
that the daemon and every process the owner started are gone; survivors are killed and the case
fails. `InstalledProject.cli_argv` always passes an explicit `--session-dir`. Cases that need a
built project copy the session's `w_project`, one `lake build` of `W_TEMPLATE`. [process_tree.py](../tests/beam_test/process_tree.py) identifies processes by
PID and creation time (through `psutil`) so a reused PID is never signalled. The session `second_installation`
fixture is a hard-linked copy of the staged installation. Save replay runs each project's Lake from
the installation target its `lean-toolchain` selects, never an ambient or Elan-resolved command, so
the SDK used to build Beam cannot choose the oracle.

**Strict JSON and watchdogs.** Rebuilt suites and the native driver run JSON-producing commands
through `run_json_command` in [process_watchdog.py](../tests/beam_test/process_watchdog.py). It
decodes the complete stdout bytes strictly, before the bounded tails, and rejects anything other
than one JSON value. The watchdog captures stdout/stderr in files and reads at most the final 1 MiB
of each, so inherited writers cannot keep output collection waiting for EOF. This bounds the
returned strings, not disk usage. On timeout it exits 124 after cleanup, targeting only its owned
POSIX process group or its Windows process tree through
[`taskkill /PID ... /T /F`](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/taskkill).
Process creation is outside the wait deadline; cleanup has separate five-second bounds for the
Windows tree-termination command and direct-child reaping. A descendant in its own session stays
outside it.

**MCP client.** [PipeLineReader](../tests/beam_test/pipe_lines.py) keeps one byte buffer per stream.
The MCP client's paused manual reads and continuous reader share that buffer. Starting the
background reader transfers consumption without losing read-ahead. Dedicated readers can block
on all supported platforms. Deadline reads wait for pipe readiness: `select` on POSIX, and
`PeekNamedPipe` polling on Windows, which has not run there yet.

Use the [`McpClient`](../tests/beam_test/mcp_client.py) as a context manager for disposal and call
`finish()` to verify a successful exchange. Completion closes stdin, waits for the server, drains
both output pipes, and checks requests, exit status, and stderr. Scenarios that deliberately
suppress replies or close stdout declare those expectations at completion. If a pipe worker
survives the disposal deadline, the client reports unconfirmed cleanup and retains the owned
environment. Fixtures that spawn detached descendants with redirected pipes own their settlement.

The client bounds frame sizes and retained notifications and reports overflow as a test failure.
Trace scenarios collect matching phase receipts separately so their waits survive stderr tail
eviction. Scenario waits wake on new observations, and an unsatisfied wait fails on reader errors,
stdout EOF, or disposal. Ordinary requests use fresh string or integer IDs. Use the raw frame API
for malformed traffic and `request_reusing_id()` for deliberate reuse of a consumed ID.

Pass JSON params and tool arguments as the scenario intends to send them. An omitted member and
an explicit null reach the server differently. Use the builders in
[mcp_scenarios.py](../tests/beam_test/mcp_scenarios.py) to add workspace or modern metadata when
the case calls for it. Read rendered headers and bounded sections through
[mcp_text.py](../tests/beam_test/mcp_text.py). MCP stdio tests copy the
[declared project inputs](../tests/beam_test/project_inputs.py) from `tests/save_olean_project`; a
case that needs warm artifacts builds them in its own project.

**Failure evidence.** A case that keeps failure evidence requests `failure_evidence` from
[evidence.py](../tests/beam_test/evidence.py) and writes its packet into its own workspace. A failed
case keeps that workspace. When `BEAM_TEST_EVIDENCE_ROOT` is set, the packet is also copied into a
new directory under it; nothing already there is changed. A copy failure is printed and the case's
own failure stays its result.

Fast, Slow, and the combined macOS job upload `.beam/test-failures/` through the shared
[test-evidence action](../.github/actions/test-evidence/action.yml). Packets contain diagnostic data,
not SDK or compiled-artifact copies, and are retained for 14 days. Under local defensive
validation, the run writes evidence inside the clone's validation root. When
`BEAM_TEST_EVIDENCE_ROOT` is set, the wrapper copies that evidence at exit to a new
`beam-validate-evidence-*` directory under it and prints the path. Nothing already in that
directory is changed. If the copy fails, the wrapper keeps the validation root and says so. Use
`--keep-root` to keep the enclosing clone as well as the inner failed workspace. Remove only the
printed owned scratch directory after the evidence is no longer needed.

## Local Artifact Cache and CI Caching

Beam enables Lake's toolchain-scoped local artifact cache. Cached artifacts are restored into the
ordinary `.lake/build` layout because the wrapper, installer, and test harnesses consume those
paths directly. This lets task worktrees reuse unchanged compilation outputs without changing the
repository's runtime layout contract. For a genuinely cold Beam rebuild, point `LAKE_CACHE_DIR` at
a fresh temporary directory; Lake's `--no-cache` option controls remote package caches rather than
this explicit local package cache. Restricted automation that cannot write to the default cache
inside the elan toolchain can point `LAKE_CACHE_DIR` at a writable directory shared only by builds
using the same exact compiler. A fixed override also reaches subprocesses that select other
toolchains, so do not share it across versions. The test runner supplies its own Lake cache
directories and disables artifact caching by default. The save/checkpoint regression
suite uses separate fixture packages and disables their artifact caches so a Lake replay cannot
masquerade as a Beam-written artifact.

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
then exercises CRLF sources, inferred project roots, save/replay, native consumers, and MCP stdio.
The native build also checks `BeamTest.PathBoundaryTest` compile-time assertions for filesystem
roots, native separators, Unicode module names, and sibling-prefix rejection. The fast CLI tests
import those same assertions. It also runs the portable `beam-fast-test` groups by `--filter`.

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

For local filesystem isolation, the existing [defensive validation wrapper](../scripts/validate-defensive.sh)
can run the command in a clone:
`bash scripts/validate-defensive.sh --keep-root -- python3 tests/test-native-toolchain.py "$lean_prefix" --crlf`.
The wrapper prints its retained root; SDK relocation may require extra disk space when the clone
and installed SDK are on different filesystems.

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

## MCP Stdio Investigation

When investigating MCP stdio timeouts, prefer a focused scenario before rerunning the full smoke
suite. `--scenario progress-sync` runs `lean_sync` with an explicit workspace descriptor and a
progress token; `no-progress-sync` isolates whether a timeout depends on progress notifications or
on the underlying `lean_sync` / `waitForDiagnostics` path.

```bash
lake build Beam.LSP:shared beam-daemon lean-beam-mcp
PYTHONDONTWRITEBYTECODE=1 python3 tests/test-mcp-stdio.py \
  --scenario progress-sync \
  --repro-runs 100 \
  --timeout 30 \
  --slow-threshold 5 \
  --server-trace
```

On failure, the timeout report includes the client label, recent pending and completed requests,
an event timeline with recent notifications, the stderr tail, and the fixture child's PID and
working directory. It reports the launch's effective trace and watchdog settings and the stdio
runner's CPU and platform context. `--server-trace` adds `lean-beam-mcp` and broker trace lines to
that stderr tail without changing normal test stderr expectations.

To look for scheduler-sensitive behavior locally, prefer a low-core or CPU-contended run. On a
large machine, run `stress-ng --cpu 24 --timeout 90s --metrics-brief` in one shell and the
parallel repro scenario in another while the stressors are active:

```bash
PYTHONDONTWRITEBYTECODE=1 python3 tests/test-mcp-stdio.py \
  --scenario progress-smoke-parallel \
  --parallel-workers 8 \
  --repro-runs 10 \
  --timeout 30 \
  --slow-threshold 5
```

`BEAM_MCP_STDIO_WAIT_DIAGNOSTICS_WATCHDOG_MS=10000` emits a broker trace if a `waitForDiagnostics`
barrier is still pending after that many milliseconds. Slow runs the stdio harness with
`BEAM_MCP_STDIO_TIMEOUT` defaulting to 60 seconds and `BEAM_MCP_STDIO_SERVER_TRACE=1` by default;
set `BEAM_MCP_STDIO_SERVER_TRACE=0` only when intentionally checking the quiet stderr path. Keep
`--timeout 30` for local repro attempts unless you are specifically checking the CI budget.

The installed MCP smoke (`tests/lib/installed-mcp-smoke.py` for the installer and native suites,
`tests/beam_test/installed_mcp_smoke.py` for Fast) bounds each request by its `--timeout` argument
(60 seconds by default) and completion by 30 seconds. The suites run it under
`tests/lib/process_watchdog.py`, with `BEAM_MCP_SMOKE_WATCHDOG_SECONDS` defaulting to 600 seconds;
this external watchdog covers stalls beyond those individual waits, including blocked I/O.

## Maintainer Surface

Run `python3 scripts/beam-test.py maintainer` for local workflow helpers.
Its component checks are listed here for focused debugging, not as additional required commands:

- [tests/test-validate-defensive.sh](../tests/test-validate-defensive.sh): under the runner, its
  outside and fixture roots are allocated in the runner-owned `TMPDIR`, so runner cleanup also
  covers a watchdog kill
- [tests/test-ci-macos.py](../tests/test-ci-macos.py) and
  [tests/test-macos-platform-driver.py](../tests/test-macos-platform-driver.py) check the macOS workflow.

Fast also runs defensive isolation. The Python unit selection owns the offline
toolchain-compatibility ownership checks.

Run these when the change touches [scripts/validate-defensive.sh](../scripts/validate-defensive.sh)
or the macOS workflow scripts.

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
| Lean plugin | Complete LSP suite | Complete LSP suite |
| Wrapper and stdio lifecycle | All slow-suite scenarios, with one stdio iteration and one restart cycle | All slow-suite scenarios, with four stdio iterations and three restart cycles |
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

Each layout runs shell lint once per operating system, separately from the slow suite. The slow
suite owns the MCP stdio harness, defaulting to four iterations and three restart cycles; the fast
suite retains protocol, projection, and installed stdio smoke coverage. The LSP suite builds its
own prerequisites, so the workflow does not run a separate build before it. The `all` suite also
runs shell lint once alongside its product suites.
`BEAM_MCP_STDIO_ITERATIONS` and `BEAM_MCP_STDIO_RESTART_CYCLES` select repetitions; the workflow
sets both to one only for the verified macOS PR platform profile. Both counts must be positive;
zero or negative values fail before any scenario starts. Timeouts and scenario assertions are unchanged.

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
  selections from `beam-fast-test` under a 30-second watchdog per group.
- `lsp`: `python3 scripts/beam-test.py lsp`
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
