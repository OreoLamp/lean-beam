# Testing

Test suites, fixtures, and qualification commands for this repository. Run the focused suite for
your change before finishing (see [AGENTS.md](../AGENTS.md#working-safely)); for test-design
principles and Beam's repository risk checklist, see
[QUALITY_AND_REVIEW.md](QUALITY_AND_REVIEW.md#writing-tests).

The repository treats testing as three distinct surfaces:

- `LSP`: every method registered by the Lean plugin in [Beam/LSP/Plugin.lean](../Beam/LSP/Plugin.lean)
- `Beam`: broker, daemon/client protocol, CLI wrapper, install/runtime packaging, MCP, toolchain support
- `Maintainer`: local workflow helpers and defensive validation wrappers that are not part of the product surface

This split is organizational. It is also the supported top-level test layout.

## Choosing a Suite

Choose a suite by the behavior being changed. Iterate with the focused command, and run the
qualification command when a broader local signal is useful. The individual fixtures below map
coverage. The [CI map](#ci-map) lists the suites run by each job.

Run `./scripts/beam-test.sh <suite>` from the checkout. The launcher selects its own checkout and
clears inherited uv project selectors and startup hooks before it invokes `uv run beam-test`.
With ordinary project settings, `uv run beam-test <suite>` from the checkout also works.
Name several suites to run them in one invocation, such as `./scripts/beam-test.sh install slow`.
Checks shared by the selected suites run once, and the final summary covers all of them.

| Suite | Coverage |
| --- | --- |
| `unit` | Lean pure cases and Python unit cases. When `unit` is the only suite, use `-k`, `-q`, `-v`, `-x`, or `--durations N` to adjust the Python run. |
| `fast` | All four Lean selections, Python unit cases, checkout process checks, and same-compiler installed workflows. |
| `slow` | Multi-toolchain MCP, wrapper, and save workflows through a temporary installation. |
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
| Plugin requests, positions, cancellation, or handles | `./scripts/beam-test.sh lsp` | `./scripts/beam-test.sh all` |
| Broker protocol, streams, barriers, or MCP projection | `./scripts/beam-test.sh fast` | `./scripts/beam-test.sh all` |
| MCP stdio lifecycle or workspace routing | `python3 tests/test-mcp-stdio.py --iterations 1 --restart-cycles 1 --timeout 60` | `./scripts/beam-test.sh all` |
| Save replay | `bash tests/test-beam-save-olean.sh` | `./scripts/beam-test.sh all` |
| Wrapper or installation lookup | `./scripts/beam-test.sh slow` | `./scripts/beam-test.sh all` |
| Installer or runtime layout | `./scripts/beam-test.sh install` | `./scripts/beam-test.sh all` |
| A bundled distribution for any release or nightly SDK | — | `python3 tests/test-native-toolchain.py /path/to/SDK` |
| Standalone admission for a particular Lean version | — | `bash tests/test-beam-toolchain-compat.sh TOOLCHAIN` |
| Maintainer workflow helpers | `./scripts/beam-test.sh maintainer` | `./scripts/beam-test.sh all` |
| Shell scripts | `bash scripts/lint-shell.sh` | `bash scripts/lint-shell.sh` |

The focused stdio, wrapper, and save scripts need `BEAM_TEST_INSTALLATION`; see
[Beam Surface](#beam-surface). A relative installation path is resolved from the directory
where you invoke the script. These workflows require IPv4 loopback and an installation that
contains the runtimes named by their fixtures. For risky installation or wrapper validation, the
defensive wrapper runs in a cloned checkout with fake homes. By default it runs
`./scripts/beam-test.sh install slow` there; pass `-- <command...>` to run something else. The clone
and its nested scratch use `/tmp` by default. Select a disk-backed root for a cold build on hosts
with a small `/tmp`.

```bash
BEAM_TEST_TMP_ROOT=/var/tmp bash scripts/validate-defensive.sh
```

A new compiler version should be an input to an existing qualification command, not another runner
with its own checkout, cleanup, and reporting behavior.

Importable Lean test code lives under [tests/lean/BeamTest](../tests/lean/BeamTest) and is exposed
to Lake as the `BeamTest` library. The rest of [tests](../tests) contains shell and Python
entrypoints, scenario scripts, interactive golden inputs, fixture projects, and shared test helper
scripts.

Python staging and MCP stdio tests copy the [declared project inputs](../tests/beam_test/project_inputs.py)
from `tests/save_olean_project`. The snapshot admits regular files and rejects symlinks in declared
paths. A case that needs warm artifacts builds them in its own project. A unit check requires
the declared list to match the fixture's files, excluding Lake's and Beam's generated state.

The LSP surface also has a lightweight coverage registry under
[tests/lsp-coverage](../tests/lsp-coverage). The registry ties every method registered by
[Beam/LSP/Plugin.lean](../Beam/LSP/Plugin.lean) to concrete test pointers and required coverage
tags such as isolation, stale-edit, cancellation, handle lifecycle, and mixed concurrency.
Method-isolated Lean request tests live under
[tests/lean/BeamTest/LSP/Requests](../tests/lean/BeamTest/LSP/Requests), with
[tests/lean/BeamTest/LSP/RequestSurfaceTest.lean](../tests/lean/BeamTest/LSP/RequestSurfaceTest.lean)
remaining as the aggregate request-surface runner.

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
variables before importing the harness. Run the combined unit suite with `./scripts/beam-test.sh unit`.
The Python test entrypoints reject optimized execution because it removes test assertions.
Owned environments carry `BEAM_TEST_ENV_ROOT`. A legacy Python runner applies its declared phase
at entry. Under an aggregate it allocates its root inside the aggregate's temporary directory.
Git fixture processes clear inherited repository selectors, user config, templates and hooks.
Explicit test settings are applied after that baseline. Pass `McpClient` only per-case
overrides in `extra_env`, not a copy of the caller's environment.

The installer suite and its publication, lock and prune scripts create their temporary trees under
`/tmp`. Where `/tmp` is a small tmpfs, set `BEAM_TEST_TMP_ROOT` to an existing absolute directory
outside any Git checkout, for example
`BEAM_TEST_TMP_ROOT=/var/tmp ./scripts/beam-test.sh install`. On a host with little memory,
Lake can fail with `ENOMEM` while it starts Lean compiler processes for Slow's second toolchain.
The policy passes `LEAN_NUM_THREADS` through, so `LEAN_NUM_THREADS=4 ./scripts/beam-test.sh slow`
limits that parallelism. The cleanup
guards in [tmp-guards.sh](../tests/lib/tmp-guards.sh) accept only that root's owned
trees registered at allocation. Missing Elan SDKs cause the install and slow fixture seeding
steps to report the required selector. A host skip names the case and its prerequisite. Quiet
steps still print these records. CI and `BEAM_TEST_FORBID_HOST_SKIPS=1` reject them.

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
- use [tests/lib/beam-wrapper-common.sh](../tests/lib/beam-wrapper-common.sh) for repeated shell
  polling and JSON assertions so failures print captured context consistently;
- keep `document_progress` and readiness distinct: completed progress is part of the barrier
  contract for `sync`, `save`, and `close-save`, but on other wrapper requests it is a
  synchronization marker only.

## LSP Surface

Primary entrypoint:

- `./scripts/beam-test.sh lsp`
- [tests/lsp-coverage/check.py](../tests/lsp-coverage/check.py) validates LSP coverage metadata
  before the executable LSP tests run.

The suite builds `beam-lsp-test` and `beam-lsp-scenario-test` once for the interactive and
scenario fixtures. The scenario API, stress, MCTS, parallel-grind and search-report cases run
directly through `lake env lean --run`. The manual search-report script builds its executable
on demand.

Current LSP coverage includes:

- interactive file-anchored regressions through [tests/interactive](../tests/interactive) and [tests/lean/BeamTest/LSP/TestRunner.lean](../tests/lean/BeamTest/LSP/TestRunner.lean)
- multi-document and async scenario coverage through [tests/scenario](../tests/scenario) and [tests/lean/BeamTest/LSP/ScenarioRunner.lean](../tests/lean/BeamTest/LSP/ScenarioRunner.lean)
- programmatic scenario API coverage in [tests/lean/BeamTest/LSP/Scenario/ApiTest.lean](../tests/lean/BeamTest/LSP/Scenario/ApiTest.lean)
- shuffled concurrent workload coverage in [tests/lean/BeamTest/LSP/Scenario/StressTest.lean](../tests/lean/BeamTest/LSP/Scenario/StressTest.lean)
- dedicated handle API, restart, lifecycle, and nested-failure steps in
  [tests/lean/BeamTest/LSP/Handle](../tests/lean/BeamTest/LSP/Handle). The lifecycle checks reject old
  handles after an edit or close/reopen and continue a freshly minted handle.
- full registered LSP request coverage through request-family tests under [tests/lean/BeamTest/LSP/Requests](../tests/lean/BeamTest/LSP/Requests), aggregated by [tests/lean/BeamTest/LSP/RequestSurfaceTest.lean](../tests/lean/BeamTest/LSP/RequestSurfaceTest.lean), including `$/lean/todo` and `$/lean/runAt` composition; the agent corpus [tests/save_olean_project/TodoAgentSmoke.lean](../tests/save_olean_project/TodoAgentSmoke.lean) pins one whole-file `todo` item per common proof mistake, with its goal, and a `runAt` solution for each at the item's position, including term placeholders and a handle continued from one
- tactic-sequence parsing in [RunAt/BasicTest.lean](../tests/lean/BeamTest/LSP/Requests/RunAt/BasicTest.lean): newline- and `;`-separated tactics, comments and nested bullets, more-indented argument continuation, a line break that must end `intro`'s binders instead of naming one after the next tactic, the same text through a `runWith` continuation, rollback of a continuation whose second tactic fails (no successor handle; a non-linear parent stays reusable, a linear parent is consumed), and a clear error for comment-only text
- placeholder probes in the same file: tactics at an unfilled `sorry`, `_`, or `?x` term run against its goal, with its local context and instances, from its first character through its end, inside a tactic proof as well; a hole that elaboration filled keeps the command basis, and a `?_` whose goal a later tactic solved or closed with `sorry` keeps the tactic basis; a stored handle continues goals the tactics leave; placeholder contexts with `let` values, local instances, open namespaces, local notation, and section or header universes; a local introduced by one probe visible only through its stored handle, also across concurrent probes; handles stored at a placeholder invalidated by an edit; and the documented self-reference limitation (a probe may use the declaration being proved, while later declarations stay unknown)
- opt-in profiling in [ProfileTest.lean](../tests/lean/BeamTest/LSP/Requests/RunAt/ProfileTest.lean): timed tactic and asynchronous command execution, failure evidence before rollback, placeholder and handle continuation, concurrent trace isolation, cancellation and edits, bounded non-rendering trace projection, late roots after early fine-grained work, duration retention with ancestor closure and stable ties, visit exhaustion, filtering heartbeat-clock nodes using recorded options, source-level profiler overrides, documented/attributed declaration boundaries, and restoration of visible profiler options. [ProfileContractsTest.lean](../tests/lean/BeamTest/LSP/Requests/RunAt/ProfileContractsTest.lean) covers direct, scoped and macro-expanded trace assertions, unexecuted quoted syntax, deferred realization, mandatory profiling on successor handles, and rejected linear calls preserving their handles. [ProfileSummaryTest.lean](../tests/lean/BeamTest/LSP/Requests/RunAt/ProfileSummaryTest.lean) checks inclusive path ranking, selection of substantial inner members past wrappers but before tiny leaves, the half-duration boundary and zero-duration cases, branching and partial trees, separate collapsed/omitted counts including undisplayed tails, observed phases, selected headers rendered once with their context, output capture and Unicode clipping without marking the projection truncated, unchanged timing, and cancellation between formatters. The resource-limit cases in `RunAt/BasicTest.lean` also cover profiled direct probes and both handle continuation modes
- auxiliary-declaration conformance in [AuxiliaryDeclarationTest.lean](../tests/lean/BeamTest/LSP/Requests/RunAt/AuxiliaryDeclarationTest.lean), comparing `runAt` with identical tactic replacements through ordinary LSP document edits, including private and nested proofs, stored-handle branches, and failure isolation
- proof-context combinations in the same fixture: universe-polymorphic kernel `decide` and `grind`, rollback within `first`, local instances and dependent induction across handle branches, native computation, `conv` under binders, and bitvector solver success and counterexamples
- available-goal execution in [AvailabilityTest.lean](../tests/lean/BeamTest/LSP/Requests/RunAt/AvailabilityTest.lean): a later tactic signals entry and waits on a gate; goal inspection and `runAt` must finish before that gate is released, with both synchronous and asynchronous elaboration
- declaration-header universes in [HeaderUniverseTest.lean](../tests/lean/BeamTest/LSP/Requests/RunAt/HeaderUniverseTest.lean): synchronous proofs use universes absent from their goals and local types, including private, nested, mutual, and handle continuations; paired document edits also preserve Lean's asynchronous unused-universe rejection
- directed proof-search branch lifetime checks in [tests/lean/BeamTest/LSP/Scenario/MctsProofSearchTest.lean](../tests/lean/BeamTest/LSP/Scenario/MctsProofSearchTest.lean)
- parallel multi-sorry workflow coverage in [tests/lean/BeamTest/LSP/Scenario/ParallelGrindBatchTest.lean](../tests/lean/BeamTest/LSP/Scenario/ParallelGrindBatchTest.lean), which queries actionable todos with `$/lean/todo`, validates one `$/lean/runAt` request per returned item, and then mirrors those exact replacements in one atomic batched `didChange`
- lightweight search-workload latency reporting in [tests/lean/BeamTest/LSP/Scenario/SearchWorkloadReport.lean](../tests/lean/BeamTest/LSP/Scenario/SearchWorkloadReport.lean) and [scripts/search-workload-report.sh](../scripts/search-workload-report.sh)

[lsp_reports.py](../tests/beam_test/lsp_reports.py) validates stdout from the suite's seeded
search workload, including its operation counts and nonnegative integer wall time. Zero is valid
at the clock's resolution. The parallel-grind workflow checks its results directly in Lean.

Run the LSP surface when the change touches request semantics, proof-vs-command basis selection, positions, cancellation, handles, stale snapshots, per-request isolation, or any method in [Beam/LSP/Plugin.lean](../Beam/LSP/Plugin.lean).

For proof-execution regressions, compare speculative execution with ordinary Lean elaboration of
the same replacement. Assert the relevant effect as well as goal closure: the auxiliary-declaration
fixture's `fresh_aux` tactic checks an actual declaration-set difference, so a cached lemma cannot
hide a missing creation path. Its handle tests retain one lemma, create different lemmas after
resuming, and check that failed attempts and sibling branches leave the original snapshot intact.
Keep ordinary Lean's own rejection cases as controls; for example, `decide +kernel` rejects a goal
containing free variables in both execution paths.

The source-context and artifact-lifetime invariants are documented beside the implementation in
[RunAt.lean](../Beam/LSP/RunAt.lean). The suggestion regressions in
[SuggestionTest.lean](../tests/lean/BeamTest/LSP/Requests/RunAt/SuggestionTest.lean) exercise fresh
tactic and command probes, then handle continuations with different input text:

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

The local-recursion tests deliberately distinguish tactic fragments from complete declarations.
Valid tactic-local `let rec` fragments, including postponed terms and nested `have`/`refine` terms,
must return an explicit unsupported diagnostic with unchanged goals and no successor handle. Their
ordinary document replacements must elaborate successfully; a nonterminating control must fail
ordinary Lean's termination check. Command probes must finalize valid recursion and reject the
nonterminating declaration. A discarded recursive branch inside `first` must leave no pending
definitions. The `postpone_exact` fixture tactic uses Lean's postponement API to ensure synthesis
after tactic evaluation is covered by the same failure and restoration boundary.

## Beam Surface

Default Beam entrypoints:

- `./scripts/beam-test.sh fast`: broker stream, barrier, request-contract, MCP projection, Python
  unit, component and integration tests, installed stdio smoke, and toolchain registry/matrix
  coverage
- `./scripts/beam-test.sh slow`: wrapper sync/save, MCP stdio stress and multi-toolchain workspace
  coverage, and save-replay coverage
- `./scripts/beam-test.sh install`: installer and installed-runtime layout
- `./scripts/beam-test.sh all`: all seven suites, with shared checks executed once

Fast's `python.integration` step runs the installed smoke checks:
[CLI identity and feedback](../tests/py/test_installed_cli.py) and
[MCP identity and protocol families](../tests/py/test_installed_mcp.py). Implicit discovery at the filesystem
root is a `test_cli_process.py` case on the checkout `beam-cli`. The [version oracle](../tests/beam_test/project_version.py) reads the checkout's
`Beam.Version.projectVersion` for the installed version checks.

Fast runs all four selections from `beam-fast-test` before installation staging:

- `pure` evaluates pure case bodies covering codecs, parsing, and policy.
- `runtime` covers in-process state, owned files, and controlled child processes without TCP
  loopback or a real Lean backend.
- `loopback` covers transports. Live daemon delivery cases also need the Lean plugin.
- `worker` uses in-process broker or MCP dispatch with a real Lean worker and plugin.

`--list` shows suite names and case IDs. `--filter PREFIX` runs matching IDs across suites,
and an invocation with no arguments runs every selection. The runner prints `start <suite> <id>`
and `pass <suite> <id>` receipts and reports failed case IDs together. Standalone daemon
fixtures bind port zero and publish their actual endpoint from the daemon process.

For focused execution from the repository root, use the fixture-owned scratch paths described in
[Test Environments](#test-environments) and set `LEAN_ABORT_ON_PANIC=1` after applying the
environment policy. Listing works with the variable unset.

```sh
lake build beam-fast-test
python3 tests/lib/process_watchdog.py --timeout 60 -- env LEAN_ABORT_ON_PANIC=1 \
  .lake/build/bin/beam-fast-test --filter broker.transport.buffered-framing
```

The runtime selection needs Python for the fake peer. Pure case bodies perform no subprocess or
clock I/O. The `output.` cases in [OutputTest.lean](../tests/lean/BeamTest/OutputTest.lean)
own the shared structured response. The CLI and MCP envelope cases check adapter placement and
format. [RenderTest.lean](../tests/lean/BeamTest/Mcp/RenderTest.lean) checks literal MCP text from
typed results and errors. `lsp.todo-scanner` pins the lexical `sorry` fallback and
`mcp.admission-pools` pins the MCP admission ledger. Pure MCP cases cover
[tool input](../tests/lean/BeamTest/Mcp/OperationInputTest.lean),
[discovery](../tests/lean/BeamTest/Mcp/DiscoveryTest.lean),
[JSON-RPC envelopes and method parameters](../tests/lean/BeamTest/Mcp/ProtocolDecodeTest.lean),
[protocol state](../tests/lean/BeamTest/Mcp/ProtocolStateTest.lean),
[admission classes](../tests/lean/BeamTest/Broker/McpAdmissionTest.lean), and
[startup options](../tests/lean/BeamTest/Mcp/OptionsTest.lean). The runtime and worker selections also run
request dispatch, runtime admission, diagnostics, and eviction against the stateful server.

CLI decisions run in process. `cli.args.` covers argument parsing, request lowering, the global
option split, output-format selection and bounded argument echo as pure cases, and root
resolution on scratch trees (`cli.args.root-parsing`). `cli.daemon-control.session-decisions`
covers registry selection, probe observation, the stop fence and delivery, recovery and attachment
decisions as pure functions. The other `cli.daemon-control.` cases use explicit scratch session
directories, never the default control directory: absent-owner commands write nothing, a
non-private or symlinked session path is refused, and `project-doctor-report` runs the project
doctor with a stand-in Lean inspection. `cli.client-doctor.` runs `ClientDoctor.inspect` on
scratch client homes. Each case asserts that inspection leaves the tree unchanged, never runs a
configured command and never echoes a secret. The installation groups cover construction rules
(`installation.construction.`), one lookup state per case (`installation.lookup.`, including one
real `elan toolchain link` with a recorded host skip), the manifest reader against
[the checked-in corpus](../tests/fixtures/installation-manifest-corpus.json)
(`installation.manifest.`), and `runPrune` over scratch install trees (`installation.prune.`).
`worker` owns the save verdicts (`broker.save-verdict.`, including deferred compilation), the
save-import refusal matrix (`broker.save-import.`) and stale-dependency recovery plans
(`broker.recovery-plan.`).
Model proofs and negative elaboration checks run at build time through their existing targets
and dependencies.

`python.component` runs `pytest -m component` against checkout build products, without Fast's
staged installation. Cases that need the installed layout stage the checkout themselves (the
session `checkout_installation` fixture, or their own installations), and cases that need TCP
request the `loopback` fixture. The autouse `settled_resources` fixture fails a unit, component,
integration or slow case that leaves a running child, an open descriptor, a thread or a temporary
file; the non-unit tiers give adopted descendants a bounded settle, and those that already exited
are reaped. On failure Fast retains its workspace, including each case's `tmp_path`. The
modules own process-boundary contracts only:

- [test_cli_process.py](../tests/py/test_cli_process.py): exit status and stream bytes per
  format, named-input admission (directories, missing and unreadable files, FIFOs and devices
  before any read, loops, admitted symlinks, stdin), argument errors before project selection,
  escaped stderr, and `Cli.run` failure classification on `beam-cli-fixture`.
- [test_cli_signals.py](../tests/py/test_cli_signals.py): interrupt-watcher signal disposition,
  pending-input SIGINT, and stdout and stderr writer faults on `beam-cli-fixture`.
- [test_cli_doctor.py](../tests/py/test_cli_doctor.py): project doctor streams and exit status
  (`cli.daemon-control.project-doctor-report` owns the report), and client doctor exit severity,
  formats and usage over real files that it must not change (`cli.client-doctor.` owns
  inspection). The installer suite still runs
  [tests/test-client-doctor-installed.py](../tests/test-client-doctor-installed.py) against real
  installer output.
- [test_installation_entrypoints.py](../tests/py/test_installation_entrypoints.py): shipped entry
  points never select foreign components or attach across installations; control stays with the
  owning installation; the ELF search-path row records a host skip where the host linker adds a
  fallback `RUNPATH` (T0A-09).
- [test_mcp_application.py](../tests/py/test_mcp_application.py): discovery without a runtime,
  raw stdio framing, and reply ID spelling against the checkout frontend.
- The installation modules ([construction](../tests/py/test_installation_construction.py),
  [nonstandard layout](../tests/py/test_installation_nonstandard_layout.py),
  [lookup remedy](../tests/py/test_installation_lookup_remedy.py),
  [manifest](../tests/py/test_installation_manifest.py)): the Lake environment, installer
  frontend and target-SDK selection on `beam-installation-construction-fixture`, the nonstandard
  SDK adapter, execution of the emitted lookup remedy, and the native CMake manifest writer and
  installer validator against the corpus that `installation.manifest.corpus` reads.

`python.integration` runs `pytest -m integration` after `fast.stage`, on Fast's staged
`work/installation` (`BEAM_TEST_INSTALLATION`, through the `installed_runtime` fixture), and needs
`loopback`. Like `python.component`, an empty selection fails the step, and a failure retains the
Fast workspace. These modules start a real foreground owner, daemon and backends from the staged
`bin/lean-beam`, and assert process facts only (liveness, exit statuses, descriptor bytes):

- [test_installed_daemon_sessions.py](../tests/py/test_installed_daemon_sessions.py): readiness
  receipt against the published descriptor, attach and refused attach with a request in flight,
  stop ordering and generation replacement, daemon and owner loss or pause, drain fences, project
  root removal, and SIGINT during a request. Each case runs on its own copy of a module-scoped
  project template and an explicit session directory under `tmp_path`; the in-flight request is a
  `run-at` probe that holds until the case releases or cancels it.
- [test_installed_sandbox.py](../tests/py/test_installed_sandbox.py) (Linux): the owner inside a
  `bwrap --unshare-pid` namespace and each client command in a fresh one; cross-namespace attach,
  a paused holder with no lease artifacts, and holder death through pipe EOF with one
  `brokerTransportFailure` incident for that generation. Without `bwrap` or PID-namespace
  permission it records the host skip `sandbox-namespaces`.
- [test_installed_session_remedies.py](../tests/py/test_installed_session_remedies.py): a bare
  `lean-beam` remedy runs as printed through `PATH` and reaches the installation that printed it;
  the owning installation's absolute `bin/lean-beam` stop remedy runs as printed with a second
  installation first on `PATH` and stops the original owner.

The shared `foreground_owner` helper in
[installed_project.py](../tests/beam_test/installed_project.py) decodes the stdout readiness
receipt and, on exit, requires owner exit 0 and that the daemon and every process the owner started
are gone; survivors are killed and the case fails. `InstalledProject.owner()` and
`test_installation_entrypoints.py` both use it, and `InstalledProject` always passes an explicit
`--session-dir`. [process_tree.py](../tests/beam_test/process_tree.py) identifies Linux processes by
PID and kernel start time so a reused PID is never signalled. The session `second_installation`
fixture is a hard-linked copy of the staged installation.

The installed stdio workspace-drop gate holds a request pending until the client observes
progress with the numeric token `1.5`.

Additional Beam lanes:

- [tests/test-beam-toolchain-compat.sh](../tests/test-beam-toolchain-compat.sh) `<toolchain>`: exact
  validated or release-line-compatible bundle qualification, admission diagnostics, module save/replay
  (including the required `.ir.sig` companion), and stale-import diagnostic wording compatibility
- [tests/test-save-trace-format.py](../tests/test-save-trace-format.py): independent target-Lake
  decoding and artifact-hash verification of a broker-written trace, per toolchain for
  toolchain compatibility and native qualification. Repeat `--lean-prefix <SDK>` to check the
  same trace against several SDKs without rebuilding them.
  [test_save_trace.py](../tests/py/test_save_trace.py) runs the same reader check on the
  repository SDK, and a POSIX file-size-limit case for buffered write failure.
- [tests/test-native-toolchain.py](../tests/test-native-toolchain.py) `<SDK-prefix>`: native
  build/install, relocation, installed-runtime, and save/replay qualification for any supplied SDK

Current Beam coverage includes:

- fast Beam daemon smoke, broker stream ordering, save-stream, wrapper-readiness codec checks,
  buffered TCP framing and receive cancellation,
  backend-startup failure with provisional backend cleanup, tracked-diagnostic dedup,
  exact broker request-handle lifetime, identity-matched daemon-generation probes, a standalone
  streamed request that ends in one response and a clean EOF, terminal shutdown response delivery,
  framed errors for oversized initial requests and the first-message timeout, exit status 0 after
  shutdown even when the requesting TCP client resets its connection, protocol tests,
  and validated-toolchain/release-line CI policy consistency through
  `./scripts/beam-test.sh fast`
- wrapper sync/save coverage through [tests/test-beam-wrapper.sh](../tests/test-beam-wrapper.sh),
  run as `slow.wrapper`. Its former probe and diagnostic slices are owned by `broker.lean.*` and
  Tier 1; its handle and toolchain-selection slices by `tests/py/test_launcher_scripts.py` and
  `tests/py/test_installation_entrypoints.py`; its runtime slice by the installed integration
  modules above
- installed daemon lifecycle coverage in
  [test_installed_daemon_sessions.py](../tests/py/test_installed_daemon_sessions.py) and
  Linux-only PID-isolated sandbox coverage in
  [test_installed_sandbox.py](../tests/py/test_installed_sandbox.py), described under
  `python.integration` above
- zero-build save replay, structured-setup support, batch-only-argument rejection, and stale-save
  race coverage in
  [tests/test-beam-save-olean.sh](../tests/test-beam-save-olean.sh)
- install flow, installed runtime layout, manifest metadata, exact/compatible construction targets,
  shell/Lean owned-root marker parity, required artifact and executable-mode validation,
  complete immutable installation reuse, incomplete-manifest rejection,
  `doctor`, installed-state pruning, and installed MCP wrapper coverage
  in [tests/test-beam-install.sh](../tests/test-beam-install.sh). Its prune step still runs
  [tests/test-beam-prune.sh](../tests/test-beam-prune.sh); prune planning, refusal and lock timeout
  are owned by `beam-fast-test --filter installation.prune.`.
  Fast and native SDK qualification also run `beam-fast-test --filter installation.prune-lock.` for cleanup before and after
  PID initialization, immediate reacquisition, untouched contending locks, and preservation of
  typed operation and cleanup failures without recursively deleting unexpected contents.
  [tests/test-install-lock.sh](../tests/test-install-lock.sh) covers shell installer exit statuses,
  lock and staging cleanup failures, preserved contents, and success reporting after lock release.
  The installer suite also runs [tests/test-installation-construction-native.py](../tests/test-installation-construction-native.py):
  two cache-disabled two-target constructions for the independent rebuild comparison, followed by
  fixture-owned Lake cache reuse for legacy-state and later-target failure cases.
  The cache stays inside the fixture's temporary root. Compiler qualification, installed hashes,
  immutable generation reuse, and failure publication checks remain active; retained artifacts
  are rehashed after the warm and failure cases and must have independent inodes.
- MCP protocol-family selection, projection, modern and legacy stdio, and installed smoke coverage

Run the Beam surface when the change touches broker protocol or transport, request/progress/diagnostics streams, daemon session or restart logic, wrapper CLI behavior, installation lookup or construction, install layout, `doctor`, save replay, save barriers, and MCP.

For save-only work, use [tests/test-beam-save-olean.sh](../tests/test-beam-save-olean.sh) as the
local development loop. The slow and aggregate Beam suites remain useful CI or pre-release signals,
but save replay by itself does not require running them locally.

Focused stdio, wrapper, and save scripts consume a complete installation through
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

`./scripts/beam-test.sh slow` constructs its own complete installation before invoking these scripts.
For focused same-compiler checks, `python3 tests/installation_fixture.py <DIR>` stages the already
built repository SDK artifacts. The Fast suite uses this staging helper for its installed transport
tests.

[test_lake_save_preflight.py](../tests/py/test_lake_save_preflight.py) runs the checkout Lake
helper. Package and library `moreLeanArgs` must fail before a dependency-fetch
marker is written, even with a stale source hash. A structured `leanOptions` control must reach
that marker. The broker save-stream test checks that these setup errors retain the completed sync
verdict and progress through both save and close-save.

[test_save_finalization.py](../tests/py/test_save_finalization.py) runs the non-shipped daemon
fixture and the real Lean plugin. Explicit helper readiness/release gates
cover changed and identical-text replacements after artifacts commit, exact and unchanged
closures, retained replacement handles, historical saves, absent documents, and workspace loss.
A prepare-helper gate also verifies that a stale basis preserves the preceding trace and
artifacts before save dispatch. Both native fixture gates run after the helper's ownership
handshake, wait at most 25 seconds for explicit release, and use no production test hooks.
The prepare gate precedes real preparation; the identical-text replacement retains the source
bytes and modification time. Pure document-state tests cover ordered acceptance identity and
refused late progress; protocol and MCP projection tests retain committed failure evidence.
The save-finalization daemon must acknowledge shutdown and exit with status zero. If a
component case fails, Fast prints and retains its workspace, including each case's `tmp_path`.

The fast suite also runs [tests/test-lake-helper-lifetime.py](../tests/test-lake-helper-lifetime.py)
against the actual staged daemon and a non-shipped helper client. A fresh public `lean-beam serve`
holds Lake evaluation behind a latch for over 31 seconds, then releases it and checks completed
`sync` progress and save readiness. Before release, stderr must explain that configuration is
loading while stdout contains no readiness result. Flushed stdout/stderr fragments without a
newline must reach stderr before the helper's release gate, including non-TTY cases without
forced progress. CLI interruption and owner loss exercise cold-load cleanup.
The helper's direct scenarios (success, abrupt exit, cancellation, parent loss) and its
cleanup-failure receipts are component cases in `tests/py/test_lake_helper_process.py`, on the
checkout fixture, the checkout `beam-daemon` and the repository SDK.
With `BEAM_PROGRESS=1`, the same held `serve` receives periodic raw output for eight seconds and
must suppress redundant waiting reminders during that output. Reminders must resume once output
goes quiet, with no reminder before five seconds and at least five seconds between reminders.
This reuses the existing 31-second hold rather than adding another slow test scenario.
Normal stop must report acknowledged shutdown without a warning, and both stop and interruption
must release the owner pipe without forced daemon termination. The foreground owner still has
the same 15-second exit assertion.
The `beam-fast-test --filter broker.output.` cases check strict text-event decoding, preservation
of accepted text before the terminal response, and execution cleanup while a gated writer remains
blocked. Cancellation must reject pending and late optional output. Required diagnostic overflow
must fail delivery explicitly.
The portable `broker.workspace-output.*` cases check raw pipe capture, short flushed UTF-8
fragments, bounded overflow and omission markers, and cancellation of an active output flood.
Their producer is `beam-daemon-fixture workspace-output-producer` or `workspace-output-flood`,
so no separate fixture executable is linked.
The `broker.backend-process.*` cases check wait and termination outcomes. The fast suite and
native toolchain jobs run both groups.
The MCP output fixture checks repeated empty-buffer wakeups, a completion tail behind a blocked
writer, shared storage including escaped envelope metadata, legacy delivery-time log filtering,
immutable modern logging, and cancellation/reuse. The real helper fixture requires raw output
notifications before the helper is released in both MCP protocol families.
In the standalone fast suite, the held CLI fixture also clones a local git dependency and checks
that normal Lake information and warnings remain visible while trace entries are hidden. Native
qualification keeps its forbidden-Git shim active and runs the helper lifecycle and streaming
cases without that dependency. CLI presentation tests put omission
markers on separate lines and recover from truncated UTF-8 lines spanning multiple chunks.
The fixture also checks completed requests, abrupt helper exit with a live descendant, explicit
external watchdogs, cancellation, and parent death, then cancellation/drop and
EOF shutdown through both legacy and modern MCP. Save preparation is also cancelled with a
retained document/backend after its Lake configuration changes; one modern MCP case holds that
helper for over 31 seconds before cancelling it. Independent CLI and MCP cases run concurrently
so these real-time checks overlap. A stalled configuration records helper and
descendant PIDs before cancellation, so an unrelated early error cannot satisfy the test. The
external watchdog bounds the fixtures; loading the server environment and preparing a save have
no fixed production deadline. Save-trace finalization runs locally in the broker. Run this fixture on
Windows and macOS as well as Linux when changing the native process-job implementation. Native
toolchain qualification invokes the same fixture with `--native-prefix` against the relocated SDK
and checks both native C objects when switching compilers through the isolated native build cache.

The user-facing installer behavior, write locations, MCP registration paths, and toolchain options
are documented in [SETUP.md](SETUP.md). The notes below cover maintainer test fixtures and
offline validation knobs.

The installer, slow, and compatibility suites seed fake `ELAN_HOME` stores with symlinks to the
exact toolchains already present in the host Elan store. They require those SDKs by default and
report how to install a missing SDK. For the installer suite, set
`BEAM_INSTALL_TEST_PRESEED_ELAN=0` to exercise fresh Elan stores and explicitly allow toolchain
downloads.

Installer tests should keep filesystem side effects inside their fake homes and owned temp roots.
Use [tests/lib/install-fixtures.sh](../tests/lib/install-fixtures.sh) for installer-specific
fixtures and [tests/lib/tmp-guards.sh](../tests/lib/tmp-guards.sh) for generic shell-test cleanup
guards. Allocate deletable roots with `beam_test_mktemp_dir output_var prefix` in the shell that
will clean them up. The allocator registers each directory's identity in that shell. Use the same
root with the cleanup helpers, which also verify resolved parent paths when removing a descendant.
Set `BEAM_TEST_TMP_ROOT` to an existing absolute directory outside a Git checkout to relocate
these fixtures.

Broker Lean fixtures allocate scratch with `withScratchDir` or `withScratchProject` from
[FixtureUtil.lean](../tests/lean/BeamTest/Broker/FixtureUtil.lean). Each call creates an exclusive
directory under `TMPDIR`, which the runner places inside its owned scratch, and removes it after
the check, including after a failed fixture copy or spawn. A cleanup failure is reported together
with the check's own failure; `withFixtureCleanup` applies the same rule to a runtime close or
permission restore that a check opens itself. `withScratchProject` passes a not-yet-created child
for a fixture copy or a deliberately absent path. Broker fixture children in
[FixtureChild.lean](../tests/lean/BeamTest/Broker/FixtureChild.lean) can record the owner's first
confirmed exit, so a teardown check requires cleanup to settle the child before it returns rather
than observing the child itself.

The installer and compatibility tests read toolchain registries through
[tests/lib/toolchain-registry.sh](../tests/lib/toolchain-registry.sh). The reader trims surrounding
whitespace (including CRLF endings) and skips blank lines and whole-line comments, matching the
installer. It preserves entry order and contents for the existing policy checks.
Both suites check the read status before setup and stop on failure, including reads that emit partial
output before failing. An unlisted toolchain remains distinct from a registry read failure.
The installer's own registry loaders also check read status before consuming entries or planning an
install. Read failures preserve the underlying diagnostic on stderr and identify the policy file to
restore from the same Beam revision or make readable. Installation stops before the plan, builds,
or filesystem changes.

Run `./scripts/beam-test.sh unit -k toolchain_registry` to check normalization, read failures, and
installer policy rejection. These unit tests own retired-toolchain rejection
against the checked-in registries, malformed registry entries, release-line install planning, and
noninteractive write confirmation. Their installer fixtures invoke the real entrypoint with fake
homes and guarded setup commands; valid inputs stop at the write-confirmation boundary. The
installer suite retains interactive approvals, filesystem ownership checks, and installation tests.

For slow or offline validation, pre-seed the host elan cache before running installer tests. A
typical setup is:

```bash
. tests/lib/toolchain-registry.sh
beam_test_read_registry_entries validated-lean-toolchains |
  while IFS= read -r toolchain; do
    elan toolchain install "$toolchain"
  done

bash tests/test-beam-install.sh
```

`beam-fast-test --filter broker.save-verdict.deferred` checks deferred compilation on the
repository SDK, for both the Lake option and declaration-scoped `compiler.postponeCompile`: sync
must report the unsupported readiness reason, both save commands must reject the checkpoint, and
every prior artifact and the Lake trace must remain unchanged.

The slow suite runs [tests/test-beam-checkpoint-hashes.py](../tests/test-beam-checkpoint-hashes.py)
against its constructed installation. It covers `save`, `close-save`, both commands with module
companions, and both commands with an output-hash removal error. After weakening a provider's
theorem, the first ordinary incremental consumer build must reject the unchanged consumer; no
clean, forced build, or hash repair precedes that verdict. The fixture checks invalidation of
written output hashes, preservation of unrelated hashes, and removal of backup/staging paths
before owner shutdown. Hash-removal errors must preserve canonical bytes and leave no final trace.
For a focused run, supply `--installation PATH --toolchain TOOLCHAIN`, optionally `--case CASE`;
`--keep NEW-DIRECTORY` retains the evidence and requires a directory that does not yet exist.

`beam-fast-test --filter broker.save-import.` rebuilds imports outside Beam after a file worker
loaded them and requires `save` or `close-save` to refuse with `saveImportsChanged` while Lake
keeps treating the importer as out of date. Cases cover a direct import, a transitive change behind an unchanged direct `.olean`, a
non-`module` importer of a module-system dependency's private body, a root namespace split across
two packages, a rejected `close-save` that keeps the document, its handle and the previous
checkpoint, a dependency saved through Beam, repeated saves with unchanged imports, and an
unchanged dependency re-saved under a Lake `srcDir`, which only the publication record of its Lake
module name can refuse. The slow suite runs
[tests/test-save-import-basis.py](../tests/test-save-import-basis.py) for the one process
environment case: an owner whose inherited `LEAN_PATH` already names the project's library
directory. The `$/beam/importBasis/capture` and `$/beam/importBasis/check` LSP tests cover the Beam-save fence, a later capture of
a reused header environment, and a failed capture that must stay unknown after a body edit;
`tests/lean/BeamTest/LSP/ImportBasisStateTest.lean`, run by the LSP suite, injects a capture
whose collection throws and requires a later capture of the same environment to stay unknown; the
broker's `PublicationClaimTest` checks that a promotion stays
recorded after its document closes. For a focused run of the slow case, supply
`--installation PATH --toolchain TOOLCHAIN`.

`beam-fast-test --filter broker.recovery-plan.` owns the broker's recovery-plan matrix. The
installed [recovery-plan driver](../tests/test-recovery-plan.py) follows one plan per surface
(CLI and MCP) and shares the [project and CLI session fixture](../tests/beam_test/installed_project.py)
with the import-basis driver. It requires the old session to settle before rebuilding a
dependency externally.

`beam-fast-test --filter installation.transaction.` checks reverse recovery order, typed original and recovery errors,
and commit-cleanup failures. Fast and native-toolchain suites run it. The broker's
`beam-fast-test --filter broker.publication.` runs in Fast and native-toolchain suites and owns real-filesystem backup,
replacement, restoration, and cleanup-failure coverage. It checks a real obstruction at the last
output hash and requires all output hashes to be absent before the first canonical replacement.
LSP save scenarios check complete
ordinary and module families, partial private preparation failure, invalid output shapes, and
concurrent disjoint attempts. Optional bitcode checks run when the compiler has an LLVM backend;
otherwise the scenarios explicitly report that bitcode is unsupported.

Use [tests/test-beam-toolchain-compat.sh](../tests/test-beam-toolchain-compat.sh) to validate one
supported bundle lane at a time. The module-save case requires and removes the batch-produced IR
signature, edits `SaveSmoke.ModuleB`, and saves it through `close-save`. It checks the complete artifact
family and requires `lake --no-cache build -v SaveSmoke/ModuleB.lean` to replay the saved outputs;
`CheckModuleB.lean` then imports the saved definition and checks its new value.
`lake --no-cache build checkModuleBNative` compiles and links a consumer that calls the saved
`@[noinline]` definition; running it must print the new value. The lane also checks
that Lean's stale-import diagnostic wording
still matches Beam's temporary text-based detector while the structured Lean stale-dependency API is
pending. If bundle installation stalls on a slow machine, raise
`BEAM_TOOLCHAIN_COMPAT_TIMEOUT` from its default 600 seconds. On failure, the test prints the fake
home, agent homes, bundle directory, platform, and captured build/bundle/stale-diagnostic
log tails so the bundle or stale-diagnostic state can be diagnosed from the test log. Set
`BEAM_TOOLCHAIN_COMPAT_KEEP_TMP_ON_FAILURE=1` to preserve the fake roots for local inspection after
a failed run.

## Test fixture infrastructure

[PipeLineReader](../tests/beam_test/pipe_lines.py) keeps one byte buffer per stream.
The MCP client's paused manual reads and continuous reader share that buffer. Starting the
background reader transfers consumption without losing read-ahead. Dedicated readers can block
on all supported platforms. Deadline reads use POSIX pipe readiness.

The pytest unit harness checks for surviving threads, files in its temporary allocation
directory, and MCP environment roots after each case. On Linux it also checks open file descriptors
and adopts orphaned fixture descendants so it can detect them after their original parent exits.
The watchdog tests reap their own adopted children. Fast and Unit both run this selection under a
suite-owned pytest temporary base.

Staged pytest cases can request `installed_runtime` or `multi_toolchain_runtime` from
[conftest.py](../tests/py/conftest.py). These fixtures admit an existing staged installation and
give each case its own CLI project and MCP client. A missing or incomplete installation fails
the requesting case with the admission's recovery message. Rebuilt suites and the native driver
run JSON-producing commands through `run_json_command` in
[process_watchdog.py](../tests/beam_test/process_watchdog.py). It decodes the complete stdout bytes
strictly, before the bounded tails, and rejects anything other than one JSON value.

The save-replay shell fixture binds its commands to the project with
[beam_test_project_command](../tests/lib/project-sdk.sh). It resolves `lean` or `lake` through Elan
in the fixture directory, with inherited `ELAN_TOOLCHAIN` cleared for that observation only. The
SDK used to build Beam can differ from the fixture's SDK; putting it first on `PATH` must not choose
the replay oracle. Selection failure is an error, with no fallback to an ambient command.

The save-replay fixture uses one owned scratch workspace. It stops and collects its owners before
removing successful scratch state. Failure preserves the workspace and copies a small evidence
packet to its retained-evidence directory, or to `BEAM_TEST_EVIDENCE_ROOT` when supplied.
The packet includes compiler commands and revisions, the installation manifest,
scenario/owner logs, and the trace/setup/hash records captured before exact-target replay. Scenario
logs remain in the workspace through assertion failures and are removed only with successful
workspace cleanup. The workspace tests use the shared scratch policy described under
[Test Environments](#test-environments). The pre-replay inventory records artifact
hashes and modification times, since a failed replay check may already have rebuilt those files.
Evidence-copy failure reports the retained workspace and preserves the original test exit status.

Fast, Slow, and the combined macOS job upload `.beam/test-failures/` through the shared
[test-evidence action](../.github/actions/test-evidence/action.yml). Packets contain diagnostic data,
not SDK or compiled-artifact copies, and are retained for 14 days. Under local defensive
validation, the run writes evidence inside the clone's validation root. When
`BEAM_TEST_EVIDENCE_ROOT` is set, the wrapper copies that evidence at exit to a new
`beam-validate-evidence-*` directory under it and prints the path. Nothing already in that
directory is changed. If the copy fails, the wrapper keeps the validation root and says so. Use
`--keep-root` to keep the enclosing clone as well as the inner failed workspace. Remove only the
printed owned scratch directory after the evidence is no longer needed.

The native system-contract fixture checks non-following entry classification for ordinary files,
directories, file links, Windows junctions, dangling links, missing paths, invalid paths and
observation errors (plus FIFOs on POSIX). It checks that selector fallback requires a usable
project directory, registry/session admission rejects linked leaves before canonicalization, and
Windows publication rejection preserves existing links, their targets, trace bytes and output hashes.
On POSIX, injected publication failures check restoration of original non-directory entries, including
live and dangling file links and FIFOs. The fixture requires the injected failure to be reached before
checking rollback, so an earlier backup error cannot satisfy the preservation assertions.
Unknown Windows reparse tags remain distinct from ordinary files. Private-directory admission
continues to reject all reparse points under its stricter policy.
The Windows runner must allow file symbolic-link creation; these controls do not replace file
links with ordinary copies or skip the no-follow assertions when that prerequisite is missing.

[test_installed_session_remedies.py](../tests/py/test_installed_session_remedies.py) runs the
printed session remedies as `python.integration` cases; it does not infer producer settlement from
a remedy.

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
`tests/test-beam-checkpoint-hashes.py` instead gives each case a private `LAKE_CACHE_DIR`; that
isolates its cache rather than disabling it. Its first unchanged-consumer build is an ordinary
incremental build, with no intervening cache repair or forced rebuild.

Lake may hard-link executables to its artifact cache. On macOS, dyld can identify that inode by its
cache path, so a raw cached frontend may fail to find its sibling `lib/lean` libraries. Construction
and native packaging copy executables into independent files before running them. The application
startup regression uses that boundary; its cache-linked input simulates the hardlink layout rather
than running Lake's cache save/restore cycle. See [the application test coverage](#beam-surface)
for its discovery checks. Do not modify a cache-linked build output in place.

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
import those same assertions.

Windows construction uses the configured native SDK headers. Before construction, relative
system-include and Clang-resource directories vary independently between two caller directories
(A → B → A); both native objects' dependency hashes must change for B and return for A.
Compiler header fixtures use junctions to the official headers without copying them.

Every installed Windows entrypoint runs with only the relocated SDK's `bin` directory and Windows
`System32` on `PATH`. POSIX runtime checks retain traps for Elan and other provisioning commands.
Fixture creation invokes the captured Elan executable in a separate environment sharing the
fixture-owned `ELAN_HOME`. Selector, MCP, and helper-lifetime checks retain runtime isolation.
Windows qualification also checks that rejecting a non-private session directory preserves its
DACL, sentinel bytes, and directory entries. Owner shutdown attempts are bounded and preserve an
existing scenario failure; the separate helper-lifetime tests check descendant settlement.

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
construction provenance without downloading or building Lean.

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

## Save Replay Timeout Investigation

[tests/test-beam-save-olean.sh](../tests/test-beam-save-olean.sh) includes a save-race case
that injects a slow Lean command into `SaveSmoke/B.lean`. The command writes
`LEAN_BEAM_SAVE_RACE_SENTINEL` when elaboration reaches the intended race window, then sleeps long
enough for the shell test to edit the source file while `close-save` is still in flight.

If the sentinel is not written before `BEAM_SAVE_RACE_SENTINEL_TIMEOUT` (default 60 seconds), the
test now dumps the active save PID, runner CPU/platform context, Beam/Lean process snapshot, current
`SaveSmoke/B.lean`, the sentinel file state, daemon registry, daemon log tail, and captured save
stdout/stderr. The race and cancel-sentinel cases start their daemon with broker trace enabled by
default (`BEAM_SAVE_RACE_BROKER_TRACE=1`) and a diagnostics-barrier watchdog
(`BEAM_SAVE_RACE_WAIT_DIAGNOSTICS_WATCHDOG_MS=10000`) so macOS/low-core stalls preserve useful
phase information in the daemon log.

## MCP Stdio Timeout Investigation

When investigating MCP stdio timeouts, prefer the focused descriptor-bound sync repro before
rerunning the full smoke suite:

```bash
lake build Beam.LSP:shared beam-daemon lean-beam-mcp
PYTHONDONTWRITEBYTECODE=1 python3 tests/test-mcp-stdio.py \
  --scenario progress-sync \
  --repro-runs 100 \
  --timeout 30 \
  --slow-threshold 5 \
  --server-trace
```

That scenario runs `lean_sync` with an explicit workspace descriptor and a progress token, then
checks the resulting progress notifications. On failure, the
timeout report includes the client label, recent pending and completed requests, an event
timeline with recent notifications, the stderr tail, and the fixture child's PID and working
directory. It reports the launch's effective trace and watchdog settings and the stdio runner's
CPU and platform context.

For the same-process concurrency contract, run:

```bash
lake build Beam.LSP:shared beam-daemon lean-beam-mcp
PYTHONDONTWRITEBYTECODE=1 python3 tests/test-mcp-stdio.py \
  --scenario concurrent-dispatch \
  --timeout 40
```

This scenario covers out-of-order tool responses, exact string/numeric request-ID separation,
duplicate active-ID suppression, repeated asynchronous request-ID reuse after terminal responses,
exact modern and legacy broker cancellation, per-request progress ordering, deterministic overlap
between a gated request in one workspace and a fast request in another, single-flight first use,
simultaneous cold first use of distinct roots, stateless multi-root isolation, protection of started
cache evictions with ordering on both sides of the global fence, lazy recreation, and EOF cancellation and
teardown. The full stdio suite also checks modern request-ID reuse, synchronous and workspace-control
closed-output teardown, and rejects a proof handle carried across an MCP process restart.
`run_output_limit_isolation` exceeds the 8 MiB response limit while another workspace executes;
only the oversized request receives an output-limit error, and the session remains usable.
`run_admission_overload` sends 40 calls while the first 32 are gated, requires eight individual busy
errors before releasing the gate, then checks all admitted results and a later protocol request.
`run_diagnostic_overflow` syncs 150 errors behind a blocked writer, resumes reading one message
every 20 ms, and requires a retained diagnostic prefix, an explicit omission count, and continued
session usability. `BeamTest.Broker.McpOutputTest` deterministically fills the separate rejection
reserve, verifies backpressure without session failure, and drains output to resume admission.
Complete rejection saturation intentionally delays stdin cancellation and EOF observation.
`run_blocked_stdout_eof_cleanup` holds stdout open and unread while a completed 512 KiB response
blocks its writer, with another completed response, a protocol reply, and a protocol error waiting
for delivery. It checks successful runtime close and Lean file-worker termination before stdout
reading resumes, both with and without a workspace eviction queued behind those responses. EOF
cancels that queued eviction. Reading then resumes to check terminal response order and successful
exit. The eviction case also queues an ordinary sync request whose elaboration would write a marker:
EOF must cancel it before execution, leaving no marker or response. A fresh MCP client then syncs
that module to check that the marker fixture actually executes.
`BeamTest.Broker.McpRuntimeLifetimeTest` additionally gates a started eviction after workspace
removal commits. EOF must begin teardown of another workspace before that gate opens; the eviction
retains its committed result, and its late cleanup cannot reopen the closed MCP session.
The test stays below full rejection saturation and does not require exit while stdout is blocked. The slow
Beam suite runs
`--scenario multi-toolchain-workspaces` after installing both fixture toolchains and verifies that
one MCP process keeps both project-specific Lean sessions active.

The optional `--server-trace` flag enables opt-in `lean-beam-mcp` and broker trace lines in that
stderr tail without changing normal test stderr expectations. To look for scheduler-sensitive
behavior locally, prefer a low-core or CPU-contended run. On a large local machine, run CPU load in
one shell:

```bash
stress-ng --cpu 24 --timeout 90s --metrics-brief
```

Then run the focused scenario in another shell while the stressors are active.

For the scheduler-sensitive progress-smoke path that has reproduced timeouts locally, use the
parallel repro scenario while the stressors are active:

```bash
PYTHONDONTWRITEBYTECODE=1 python3 tests/test-mcp-stdio.py \
  --scenario progress-smoke-parallel \
  --parallel-workers 8 \
  --repro-runs 10 \
  --timeout 30 \
  --slow-threshold 5
```

Set `--server-trace` to add MCP/broker trace lines to the timeout dump, and set
`BEAM_MCP_STDIO_WAIT_DIAGNOSTICS_WATCHDOG_MS=10000` to emit a broker trace if a
`waitForDiagnostics` barrier is still pending after that many milliseconds. The slow Beam suite
runs the stdio stress harness with `BEAM_MCP_STDIO_TIMEOUT` defaulting to 60 seconds, enables
`BEAM_MCP_STDIO_SERVER_TRACE=1` for the stdio harness by default, and sets the diagnostics-barrier watchdog
to `BEAM_MCP_STDIO_WAIT_DIAGNOSTICS_WATCHDOG_MS=10000`. Set `BEAM_MCP_STDIO_SERVER_TRACE=0` only
when intentionally checking the quiet stderr path. Keep `--timeout 30` for local repro attempts
unless you are specifically checking the CI budget. Focused wrapper and
integration tests, including `tests/py/test_installed_daemon_sessions.py`, consume a
preconstructed `BEAM_TEST_INSTALLATION`; see
[the Beam test setup](#beam-surface).

The installer and native toolchain suites run `tests/lib/installed-mcp-smoke.py` against
their installed wrapper or relocated native executable; Fast calls the same checks in
`tests/beam_test/installed_mcp_smoke.py` from `test_installed_mcp.py`. It shares the external `McpClient` in
`tests/beam_test/mcp_client.py` with the stdio scenarios, the Fast workflow, and the frontend
discovery check. The launcher and request helpers live
in `tests/beam_test/mcp_scenarios.py`. The smoke starts separate servers for MCP `2026-07-28`
and `2025-11-25` and checks discovery or initialization, an explicitly workspace-bound
`lean_sync`, the missing-file error
path, and zero exit after stdin EOF. Valid sync progress need not have `done: true`; diagnostics
and artifact readiness have separate sync/save coverage. Quiet runs require empty stderr; the
native driver also repeats the check with server tracing enabled.

`./scripts/beam-test.sh unit -k installed_mcp_smoke` checks the adapter's reply checks in process:
progress summaries, envelopes, and missing-file and unsupported-source errors. Against the
[fake server](../tests/py/fixtures/fake_installed_mcp.py) it also checks that a rejected reply
still settles the server, and that the command prints its JSON summary or fails with the traced
server stderr. Framing, deadline, and completion behavior belong to the
[Python unit harness](#test-environments).

Use the client as a context manager for disposal and call `finish()` to verify a successful
exchange. Completion closes stdin, waits for the server, drains both output pipes, and checks
requests, exit status, and stderr. Scenarios that deliberately suppress replies or close stdout
declare those expectations at completion. If a pipe worker survives the disposal deadline, the
client reports unconfirmed cleanup and retains the owned environment. Fixtures that spawn
detached descendants with redirected pipes own their settlement.

The client bounds frame sizes and retained notifications and reports overflow as a test failure.
Trace scenarios collect matching phase receipts separately so their waits survive stderr tail
eviction. Trace-only scenarios record unexpected stderr independently of that tail. Scenario waits
wake on new observations, and an unsatisfied wait fails on reader errors, stdout EOF, or disposal.

Ordinary requests use fresh string or integer IDs. Manual reads with background draining paused
validate and account for replies through the same path as background reads. Manual reads check
reader errors around each bounded stdout read. Use the raw frame API
for malformed traffic and `request_reusing_id()` for deliberate reuse of a consumed ID. A reuse
scenario checks the payload of each distinct operation.

Pass JSON params and tool arguments as the scenario intends to send them. An omitted member and
an explicit null reach the server differently. Use the builders in
[mcp_scenarios.py](../tests/beam_test/mcp_scenarios.py) to add workspace or modern metadata when
the case calls for it. Read rendered headers and bounded sections through
[mcp_text.py](../tests/beam_test/mcp_text.py).
When changing a shared MCP scenario helper's return type, run its component callers with
`uv run pytest -m component tests/py/test_installation_entrypoints.py tests/py/test_mcp_application.py`.

`BEAM_MCP_SMOKE_TIMEOUT` sets each smoke request's response timeout (60 seconds by default), and
`BEAM_MCP_SMOKE_SHUTDOWN_TIMEOUT` sets the completion deadline (30 seconds by default). The suites run the
smoke client under `tests/lib/process_watchdog.py`, with `BEAM_MCP_SMOKE_WATCHDOG_SECONDS`
defaulting to 600 seconds. This external watchdog covers stalls beyond those individual waits,
including blocked I/O. Fast bounds its in-process MCP cases with the Lean selection watchdogs.

The watchdog captures stdout/stderr in files and reads at most the final 1 MiB of each, so inherited
writers cannot keep output collection waiting for EOF. This bounds the returned strings, not disk
usage: the temporary capture files can grow while the command runs. On timeout it exits 124 after
cleanup, targeting only its owned POSIX process group or its Windows process tree through
[`taskkill /PID ... /T /F`](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/taskkill).
Process creation is outside the wait deadline; cleanup has separate five-second bounds for the
Windows tree-termination command and direct-child reaping. `./scripts/beam-test.sh unit -k process_watchdog`
checks logging, nonzero exit, bounded output, exact JSON stdout, and descendant settlement,
including that a descendant in its own session stays outside it. The Windows native job runs
`python tests/test-process-watchdog.py` for real inherited handles and `taskkill` cleanup. Its native
driver also runs `tests/test-native-pid-sharing.py` for live Windows PID receipt sharing.

`./scripts/beam-test.sh unit -k runtime_boundary` checks the transitive imports of shared identity,
configuration, session, and MCP execution modules. It rejects dependencies on installation layout,
SDK discovery, managed bundle resolution, or application startup. The fast suite runs this guard.
`beam-fast-test --filter installation.construction.stage-output` passes an owned cache-linked
input through `Construction.stageOutput`. It checks that the staged file has matching bytes and
that writing it leaves the build output and its hard-linked cache alias intact. The
installation staging fixture also uses this production helper to copy its already-built outputs.
[test_installation_construction.py](../tests/py/test_installation_construction.py) drives
`beam-installation-construction-fixture`. Its environment-policy case compares construction with a
clean invocation of the repository SDK's Lake. POSIX stand-ins verify that the installer frontend
resolves its pinned selector through Elan and invokes the selected Lake, and that target
construction fingerprints the selected SDK before handing it to Lake. Invalid selector results and
failed selected commands must stop without an ambient compiler or Lake fallback. The installer
names the toolchain when Elan selects no SDK directory or the selected SDK has no executable Lake.
For a focused run, build the fixture with `lake build beam-installation-construction-fixture`, then run
`uv run pytest -m component tests/py/test_installation_construction.py`.
`./scripts/beam-test.sh unit -k skill_budget` keeps `skills/lean-beam/SKILL.md` under 10,500 bytes and
rejects removed MCP tool names throughout the skill files. The pure MCP discovery checks cap the
sum of the tool descriptions at 3,000 characters. Fast and Unit run both checks.
[test_mcp_application.py](../tests/py/test_mcp_application.py) runs the checkout frontend,
which has no installation manifest or runtime, with `BEAM_HOME` pointing at a missing
directory. Discovery must reply once, exit cleanly with empty stderr, and leave that directory
absent. The installed-layout module checks rejection of the removed `--lean-cmd`,
`--lean-plugin`, and `--beam-cli` flags.
The CLI daemon test also exercises pure SDK admission: selector aliases, exact installation identity,
compiler/provenance mismatches, and payload changes. The native installation regression checks that
an existing owner remains stoppable with malformed provenance.

`tests/py/test_installation_entrypoints.py` compares `doctor` output with and without an inherited
`ELAN_TOOLCHAIN` and a shimmed `elan which lean`, then starts an owner and runs a probe under that
override. The launcher scripts themselves (`bin/lean-beam`, `bin/lean-beam-mcp` and
`bin/lean-beam-search`) are `tests/py/test_launcher_scripts.py` cases: exit status and stream
pass-through, symbolic-link self-resolution without `readlink -f`, the fixed `libexec` companion,
and the search helper's command mapping, all against recording stub companions.
`python3 tests/test-native-provenance.py` exercises the CMake installer with fixture artifacts and
version strings containing quotes, backslashes, Unicode, and control characters. It requires
CMake 3.21 or later and runs as part of native toolchain qualification.

The focused CLI daemon test also checks that a failed stderr evidence sink does not stop pipe
draining, that sink failure observation is synchronized, and that a pipe held open past leader exit
produces a bounded `pipeStillOpen` outcome rather than an unbounded task join.

The focused harness also accepts `no-progress-sync` to isolate whether a timeout depends on MCP
progress notifications or the underlying `lean_sync` / `waitForDiagnostics` path.

## Maintainer Surface

Run `./scripts/beam-test.sh maintainer` for local workflow helpers.
Its component checks are listed here for focused debugging, not as additional required commands:

- [tests/test-codex-harness.sh](../tests/test-codex-harness.sh)
- [tests/test-validate-defensive.sh](../tests/test-validate-defensive.sh): under the runner, its
  outside and fixture roots are allocated in the runner-owned `TMPDIR`, so runner cleanup also
  covers a watchdog kill
- [tests/test-ci-macos.py](../tests/test-ci-macos.py) and
  [tests/test-macos-platform-driver.py](../tests/test-macos-platform-driver.py) check the macOS workflow.

Fast also runs defensive isolation. The Python unit selection owns offline extended-CI and
toolchain-compatibility ownership checks.

The aggregate maintainer runner skips [tests/test-codex-harness.sh](../tests/test-codex-harness.sh) when the current checkout has tracked edits, because that harness regression intentionally verifies that new task worktrees start from a clean primary checkout.

Run these when the change touches [scripts/codex-harness.sh](../scripts/codex-harness.sh),
[scripts/codex-session-start.sh](../scripts/codex-session-start.sh),
[scripts/validate-defensive.sh](../scripts/validate-defensive.sh), or
[scripts/extended-ci.py](../scripts/extended-ci.py).

## CI Map

This section describes the fork's current workflow. The inherited upstream pull-request process
is recorded separately in [Extended Fork CI](#extended-fork-ci).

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
| Native processes and filesystems | Native qualification owns portable filesystem/privacy, backend, transport, transaction/publication, prune-lock, manifest, staging, and lookup checks. [test-macos-platform.sh](../tests/test-macos-platform.sh) adds standalone CLI session lifecycle, installed entrypoints, and complete prune guards | Complete fast suite and native qualification |
| Lean plugin | Complete LSP suite | Complete LSP suite |
| Wrapper and stdio lifecycle | All slow-suite scenarios, with one stdio iteration and one restart cycle | All slow-suite scenarios, with four stdio iterations and three restart cycles |
| Installation | The slow suite's real pinned/saved-project toolchain construction and loading, focused shell publication checks, native staging and prune guards | Complete installer suite, including all validated SDKs, agent/configuration cases, independent cold rebuilds, and construction/qualification failures |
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
[tests/py/test_toolchain_ci_matrix.py](../tests/py/test_toolchain_ci_matrix.py) checks generation and
rejection in process using fixed synthetic policy cases, and validates the checked-in registries.
Two command cases check the compact output line, the error report, and that the helper reads the
policy beside the script rather than in the caller's directory.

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
- `lsp`: `./scripts/beam-test.sh lsp`
- `beam-fast`: `./scripts/beam-test.sh fast`
- `beam-slow`: `./scripts/beam-test.sh slow`
- `beam-install`: [tests/test-beam-install.sh](../tests/test-beam-install.sh)
- `beam-toolchain-compat`: [tests/test-beam-toolchain-compat.sh](../tests/test-beam-toolchain-compat.sh)
  `<toolchain>` for the latest stable point of each supported stable line plus the pinned RC before
  its stable release, on Linux and in full
  macOS mode. Combined macOS mode qualifies the repository-pinned version.
  Other RCs and superseded stable points qualify locally instead of receiving dedicated CI jobs.
- `shell-lint`: `./scripts/beam-test.sh lint`, with uv-only setup

## Extended Fork CI

Inherited from upstream and not maintained on this fork; see the [CI map](#ci-map) note.

For macOS-sensitive changes that need the complete per-version and per-suite matrix, maintainers
and Codex can request CI on the dedicated [test fork](https://github.com/ejgallego/lean-beam-ci-macos):

```bash
# Run from a clean, committed task worktree. Requires authenticated gh and SSH push access.
python3 scripts/extended-ci.py --wait
```

[scripts/extended-ci.py](../scripts/extended-ci.py) verifies the fork's exact repository name,
upstream relationship, active `ci.yml` workflow, and `BEAM_FULL_MACOS_CI=true` setting. It pushes
`HEAD` to `extended-ci/<full-commit-sha>`, dispatches CI there, and prints the commit and run URL.
It preserves local remotes and the fork's default branch. Existing runs for the same revision are
reused; failed runs must be rerun explicitly through GitHub. Without `--wait`, the command returns
after finding the run. With `--wait`, it exits unsuccessfully if CI fails.

Use `--repo OWNER/REPO` for another fork configured as above. That fork must already have an
enabled `ci.yml` supporting `workflow_dispatch` on its default branch. Redirects are rejected:
`ejgallego/lean-beam` redirects to upstream and must not be used as a testing fork.

For a fork that already has the workflow on its default branch, the one-time configuration is:

```bash
gh variable set BEAM_FULL_MACOS_CI --repo OWNER/REPO --body true
gh workflow enable ci.yml --repo OWNER/REPO
```

If GitHub disables workflows on a newly created fork, enable them in that fork's Actions tab first,
as described in [GitHub's fork workflow guidance](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#workflows-in-forked-repositories).

To inspect or retry a failed run, use its numeric ID from the reported run URL:

```bash
gh run view RUN_ID --repo OWNER/REPO --log-failed
gh run rerun RUN_ID --repo OWNER/REPO --failed
```

Compare the reported commit with the PR head before marking a PR ready. Changes made afterward
need another run. Share the run URL in review coordination; routine results belong in CI rather
than in the public PR description. A fork run is additional evidence and does not replace required
upstream PR checks.

## Coverage Gaps

The main current gaps are:

- search-style LSP coverage is correctness-heavy, but not yet a larger benchmark-style workload with much deeper branching pressure
- Codex worktree-harness regressions are documented and runnable, but separate from the default
  product CI lanes
