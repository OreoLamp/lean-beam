# Status

This branch is a personal prototype fork of Lean Beam (see the [README](../README.md)); its
interfaces and installation details change without notice.

The main product idea is a small, type-safe, isolated execution surface for Lean. Beam is the shared
thin layer on top of Lean LSP plus Beam-specific extensions: the Lean plugin provides low-level
facts, and the local Beam layer turns those facts into practical CLI, broker, MCP, and skill
workflows.

This page summarizes current capabilities and limitations. Pre-stable compatibility policy lives
in [Compatibility Policy](COMPATIBILITY.md). Exact tool and checkpoint contracts live in
[MCP](MCP.md) and [Sync and diagnostics](SYNC_AND_DIAGNOSTICS.md).

## Current Scope

### Core Lean Surface

- standalone Lean plugin for `$/lean/runAt`
- internal basis selection: an unfilled `sorry`, `_`, or `?x` term first, then a proof, then the
  command
- typed response payload with messages, traces, optional proof state, and optional follow-up handle
- optional follow-up execution through `$/lean/runWith` and `$/lean/releaseHandle`
- agent-oriented `$/lean/todo` inspection of a file or range for actionable items such as sorries,
  holes, diagnostics, code actions, and incomplete proofs. Goal-bearing items can include a
  position where `runAt` selects those goals; diagnostics and code actions need not carry a proof
  state. The operation is exposed through the broker, `lean-beam todo`, and MCP `lean_todo`.
- versioned broker/MCP code-action resolution for raw Lean code actions returned by `lean_todo`;
  clients still apply returned LSP workspace edits themselves and then update or sync the file
- small Lean semantic navigation wrappers for hover, signature help, definition, references,
  document symbols, workspace symbols, and mode-based goal inspection, exposed through the broker,
  `lean-beam`, and MCP
- explicit Lean `lean-beam sync` barrier with diagnostics wait and compact `document_progress` reporting
- zero-build `lean-beam save` development checkpoint for one synced workspace module, including
  structured Lake setup already applied by the Lean file worker
- typed sync summaries with current diagnostic/readiness counts for the synced document version

### Local Beam Layer

- foreground-owned local Beam daemon with typed `lean-beam` operations for Lean workflows
- read-only `lean-beam doctor clients` inspection for local Codex, Claude Code, Pi, OpenCode,
  Mistral Vibe, and Antigravity configuration; this does not test running clients or loaded tools
- experimental Lean wrapper commands for follow-up handle continuation and release
- `lean-beam-search` helper from the standalone installer for shorter shell branching/playout workflows
- explicit `ok` / `error` response envelopes on typed wrapper operations
- `lean-beam open-files` daemon introspection for tracked documents, including `disk_status`,
  the daemon-recorded `checkpointed` marker, and the last compact `document_progress`
- local broker workspaces keyed by explicit workspace ids, each owning its own LSP session, document
  mirror, handles, sync/save history, and metrics
- compact `document_progress` metadata on CLI and MCP results; values can be initialized,
  retained from earlier progress, or derived from a diagnostics barrier, and are not by themselves
  an operation-success or save-readiness verdict
- explicit support for installed custom elan-linked Lean toolchains through
  `--custom-toolchain <toolchain>`, recorded as constructed members of the installation
- conservative installed-state maintenance through `lean-beam prune`, with a dry run by default,
  ownership and manifest validation
- a [native build/install interface for Lean distributors](TOOLCHAIN_BUNDLING.md), using one selected
  Lean installation and its bundled Beam artifacts without standalone runtime caches

### MCP And Agent Integration

- installed experimental `lean-beam-mcp` stdio server exposing the curated Lean Beam tool set
  through stateless MCP `2026-07-28`; initialization-based MCP `2025-11-25` remains available during
  the transition
- MCP implementation backed directly by the broker runtime rather than by a second daemon/client
  connection
- bug-report identity surfaces: `lean-beam --version`, `lean-beam-mcp --version`, and MCP
  `beam_version` for the running server process, including its manifest source revision and retained generation; malformed or replaced records
  fail identity reporting while discovery and cleanup remain available
- feedback report-card surface: `lean-beam feedback-report` (CLI-only) returns
  structured JSON containing pasteable Markdown, metadata, collection warnings, and optional
  evidence bundle paths without uploading or submitting feedback; output includes collected
  version/stats/open-file context, daemon registry context, and recent daemon incident paths;
  `confidential: true` instead omits automatically collected project debug context,
  request/response payloads, and evidence, forces HOME-path redaction, and marks the report as
  unsuitable for public posting
- request-stateless local MCP workspaces: every workspace-bound call carries
  `{"workspace":{"root":"/absolute/project"}}`; runtimes are cached lazily by canonical root,
  `lean_drop_workspace` evicts one cache (and idle workspaces/open docs are bounded automatically),
  and there is no default workspace, setup tool, startup `--root`, or Roots discovery
- curated 12-tool MCP surface for Lean file sync/readiness, speculative `lean_run_at`, goal
  inspection, environment search, todo/code-action workflows, semantic navigation, module save,
  document close, workspace drop, and server identity; exact tool shapes are documented in
  [MCP_TOOLS.md](MCP_TOOLS.md) and [MCP.md](MCP.md)
- MCP progress notifications for requests that pass `_meta.progressToken`
- MCP diagnostic log notifications for incremental Lean diagnostics during `lean_sync` (including
  `refresh: true`) and `lean_save`, with protocol-era opt-in documented in
  [MCP.md](MCP.md#progress-and-diagnostic-logs)
- MCP `lean_sync` `diagnostics: "all"` and `compact: true` options for selecting non-blocking
  diagnostics and first-line headline summaries in the final result
- bundled Lean skills for supported agent clients

### Coverage
- repo-local regression coverage around isolation, stale state, cancellation, and handle invalidation
- broker, wrapper, install, MCP, and CI coverage described in [docs/TESTING.md](TESTING.md)

## Soft Cancellation

Request cancellation in Beam is currently **soft (cooperative)**: it asks an operation to stop at a
safe boundary. It does not guarantee immediate interruption, rollback, or completion within a fixed
time. Lean must poll for interruption, and active serialization, helper work, or synchronous I/O may
need to finish before the operation can release its resources. A client may stop waiting before
backend work has settled; cancellation alone is not evidence that its files are safe to remove.

A cancelled request answers `requestCancelled`, even if Lean had already finished it. The exceptions
are saves, closes, and workspace changes that crossed their commit boundary: they report what was
committed, which cancellation does not undo. Close-save can retain its document reservation while private
preparation settles; coordinate with its caller rather than repeatedly retrying conflicting work.
See the [save contract](SYNC_AND_DIAGNOSTICS.md#command-model) and
[MCP cancellation and shutdown rules](MCP.md#concurrency-cancellation-and-shutdown) for exact outcomes.

Forced process termination and backend/channel failures are separate lifecycle events. More
responsive cancellation remains a future improvement; callers should not rely on stronger stopping
guarantees today.

## Operational Notes

The base request remains intentionally small:

- one document
- one position
- one Lean command or tactic-sequence payload
- no required command/tactic mode flag

Request-level failures stay at the transport layer. Semantic Lean outcomes stay in the normal typed
response payload.

Proof probes through `$/lean/runAt` and `$/lean/runWith` do not support newly introduced local
`let rec` declarations. They return a semantic failure with the original proof state and no successor
handle, including when the recursion is valid in ordinary Lean. Lean checks these definitions and
their termination when finalizing the enclosing declaration; a tactic fragment has no such step.
Add valid recursive definitions to the document and sync before probing their use. Command probes
that elaborate a complete declaration use Lean's normal finalization and termination checks.
See the skill's [local recursion workflow](../skills/lean-beam/references/lean-run-at-semantics.md#5-introducing-local-recursion-in-a-tactic-probe)
for saved-file validation, version updates, and handle invalidation.

Follow-up handles exist, but they should be treated as pre-stable support APIs rather than as a frozen
long-term contract. They are opaque, workspace- and document-bound, invalidated by same-document
edits, document close, worker or daemon restart, and reset/drop of their owning workspace. Exact
continuation requires an explicit handle path; separate `lean-beam run-at` calls do not chain
through hidden state.

The `lean-beam update`, `lean-beam sync`, `lean-beam save`, and `lean-beam close-save` commands are
a progression:

- `lean-beam update` opens or updates the broker's LSP mirror and returns the current document
  version without waiting for diagnostics
- `lean-beam sync` establishes the diagnostics-complete saved file snapshot for the current document
  version
- `lean-beam save` creates a development checkpoint from that server snapshot for one module
- `lean-beam close-save` creates the same checkpoint and then closes the tracked file

Position/range/document operations are version-bound across the broker, MCP, and wrapper surfaces.
Clients first update or sync a saved file, then pass the returned document version to later probes.
Workspace symbol queries are workspace-scoped and do not take a file version. The canonical
field-level contract for update, sync, save, progress, diagnostics, stale-version failures,
readiness, and recovery hints lives in [SYNC_AND_DIAGNOSTICS.md](SYNC_AND_DIAGNOSTICS.md).

If a speculative probe looks right and should become real source, the current contract is still:
make the real edit in the file, save it, then run `lean-beam sync`. After the client has written and
saved accepted text, the intended future direction is for `lean-beam update` or `lean-beam sync` to
reuse matching speculative execution rather than replaying it from scratch. Beam would still not
apply the source edit.

Programmatic wrapper consumers invoke the same typed `lean-beam` operations as human callers and
receive one final JSON response for completed broker operations and ordinary operation failures, with
human diagnostics on stderr. Broker failures retain their code and data; local usage errors exit
`2`, a missing live owner exits `3`, and request interruption exits `130`. Unexpected faults remain
`internalError`. Check the exit status and the command's output contract; see the
[CLI error and exit contract](CLI.md#cli-output-and-lifecycle-reference). Clients that require structured live
progress and diagnostics should use MCP. Beam does not install a raw generic broker client. A
foreground `lean-beam serve` process owns each wrapper daemon. Normal owner exit tears it down;
abrupt owner loss closes the ownership pipe, requests cooperative shutdown, and leaves the session
fenced for explicit recovery without imposing an independent hard shutdown deadline. Attaching
requests do not acquire daemon ownership. Broker responses require an explicit top-level
`ok` boolean, giving projection layers an unambiguous
success/error discriminator. A successful response always includes `result`; response and stream
envelopes reject undeclared fields, and typed save/close-save results reject incomplete or extended
artifact shapes. The wrapper and daemon use a streamed private transport whose correlation and
event-ordering contract is tested as an implementation boundary rather than exposed as a supported
client protocol.

`lean-beam-mcp` is the experimental stdio MCP entry point. User setup lives in
[SETUP.md](SETUP.md#mcp-setup); implementation, protocol, and tool-list notes live in
[MCP.md](MCP.md).

## Known Limitations

Each item summarizes a current boundary and links to the owning doc for full behavior and recovery
steps.

### Toolchains And Bundles

- **Experimental module flag & toolchain coupling:** Lean plugin loading currently requires
  `-Dexperimental.module=true` and is keyed to exact Lean builds rather than toolchain-agnostic.
- **Support window:** Lean 4.34–4.37 (repo default: `4.37.0`); Lean 4.28–4.33 are unsupported.
  Exact CI-validated toolchains live in [validated-lean-toolchains](../validated-lean-toolchains);
  compatible release lines in [compatible-lean-release-lines](../compatible-lean-release-lines).
- **Prebuilt targets only:** runtime requests select only complete entries in the installation's
  recorded target set (no runtime builds, downloads, or remote selector resolution). Changing a
  project's toolchain requires dropping/stopping the workspace and reinstalling or switching
  installations; see [SETUP.md](SETUP.md), [MAINTENANCE.md](MAINTENANCE.md#changing-the-project-toolchain),
  and [CUSTOM_TOOLCHAINS.md](CUSTOM_TOOLCHAINS.md).
- **Cross-toolchain isolation:** MCP can run target runtimes built from a different Lean commit than
  `lean-beam-mcp`; Lake server arguments and save traces are computed inside the target bundle's
  own process so live Lake values never cross Lean builds.

### Runtime And Sandbox Behavior

- **Sandbox permissions:** in sandboxed agent environments, Beam daemon startup (`lean-beam serve`)
  may require elevated permissions even when installed bundles and `.beam` paths are accessible;
  `operation not permitted` in `.beam/beam-daemon-startup.log` usually indicates a sandbox
  restriction rather than a bundle mismatch.
- **Explicit single-workspace CLI ownership:** `lean-beam serve` is the only wrapper command that
  starts a daemon, and each CLI session serves one frozen workspace (no dynamic workspace mutation
  or remote workspaces). Ordinary calls attach to that generation via a capability-bound,
  mode-`0600` descriptor inside a mode-`0700` session directory (`<root>/.beam` by default, or
  `--session-dir` / `BEAM_SESSION_ROOT`). See [CLI.md](CLI.md) and
  [internals/WRAPPER_SESSION.md](internals/WRAPPER_SESSION.md).
- **No automatic stale-state reclamation:** abnormal exits or unconfirmed shutdowns preserve the
  session descriptor as a fence (`shutdownUnconfirmed`, `recoveryRequired`, `unresponsive`). After
  independently confirming all original producers have stopped, use
  `lean-beam --root ROOT recover --generation ID` (same owning installation and root) to
  quarantine it; see [MAINTENANCE.md](MAINTENANCE.md#sessions-and-recovery).
- **Loopback trust boundary:** CLI daemons use authenticated loopback TCP scoped to one local OS
  account via `0700`/`0600` session permissions; direct `beam-daemon` use is maintainer-only.
  Deleting the project tree also deletes `<root>/.beam`; use an external `--session-dir` if
  exclusion must survive directory recreation.
- **Signal and disconnect cancellation:** `Ctrl-C` on an attached CLI command exits `130` with
  `requestCancelled` and drops its connection to trigger daemon-side soft cancellation;
  `lean-beam cancel ID` provides explicit cross-process cancellation. Neither confirms producer
  settlement (see [Soft Cancellation](#soft-cancellation)).

### MCP

- **Protocol scope:** `lean-beam-mcp` prefers MCP `2026-07-28` and supports `2025-11-25` as a
  transition target; older revisions are unsupported. The only transport is stdio.
- **Cold-load concurrency:** loading a workspace's Lake configuration currently holds the broker's
  shared state lock with no fixed deadline, blocking other workspaces in the same MCP process until
  it settles or the process is stopped.
- **Bounded admission and output:** stdio admits at most `--max-unfinished-requests` ordinary
  requests (default 32) plus small reserves for `lean_drop_workspace` and observation
  (`beam_version`, `ping`), returning `-32024` on overload and `-32023` when a completed response
  exceeds output budgets. See [MCP.md](MCP.md#transport-lifetime) and
  [MCP_TRANSPORT_CONTRACT.md](MCP_TRANSPORT_CONTRACT.md).
- **Closed protocol schemas:** undeclared or operation-irrelevant fields are rejected at MCP and
  broker boundaries (`_meta` remains open for protocol-defined metadata). Tool annotations
  (`readOnlyHint`, `destructiveHint`, `idempotentHint`) describe Beam-managed state, not an OS
  sandbox for arbitrary Lean metaprogramming.

### Sync, Save, And Staleness

- **Unsupported save setups:** zero-build `save` / `close-save` reject batch-only `moreLeanArgs`
  (`saveUnsupportedSetup`) and deferred compilation (`compiler.postponeCompile`); stop the session
  and run `lake build` instead. See [SYNC_AND_DIAGNOSTICS.md](SYNC_AND_DIAGNOSTICS.md#command-model).
- **No concurrent Lake builds:** running `lake build` while a Beam session has documents open is
  unsupported. As a conservative safeguard ([#370](https://github.com/leanprover/lean-beam/issues/370)),
  `save` refuses with `saveImportsChanged` when loaded imports changed, but a rebuild racing import
  load can still go unobserved. Stop CLI owners / drop MCP workspaces and confirm cleanup before
  running Lake; see
  [external-build recovery](../skills/lean-beam/references/trust-and-validation.md#external-builds-and-retained-state).
- **No live Lake config reload:** Beam does not reload lakefiles, manifests, `lean-toolchain`, or
  Lean options in a running session; stop/drop and recreate the session after configuration edits
  (`refresh` does not restart the server).
- **Development checkpoints vs. batch validation:** checkpoints capture the Lean server's accepted
  environment and can include `sorry` warnings; exceptional custom elaborators can also differ
  between server and batch modes. Use clean CI `lake build` (or the local sequence in
  [SYNC_AND_DIAGNOSTICS.md](SYNC_AND_DIAGNOSTICS.md#development-checkpoints-and-batch-validation))
  for final proof confirmation; see
  [trust and proof confirmation](../skills/lean-beam/references/trust-and-validation.md).
- **Partial file-worker crash recovery:** full crash recovery
  ([#339](https://github.com/leanprover/lean-beam/issues/339)) is deferred; only crashes that yield
  an explicit worker-failure reply can recover via `sync` reopen. Otherwise stop/drop the session
  and restart after cleanup.
- **Stale-dependency tracking:** Beam does not yet implement Lean's dynamic watched-file
  registration (external edits bypassing `sync` are outside the watcher surface), and
  `error.data.stale_direct_deps` is still broker-derived metadata rather than a native Lean signal.

### Distribution

- **Windows is experimental:** native Windows builds and CI run, but official elan Windows
  distribution remains deferred until the containing Lean SDK archive
  ([libuv 1.53.0](https://github.com/leanprover/lean4/pull/16357)) and bundled Beam revision are
  qualified together.
- **Skill distribution:** the agent skill ships in the source checkout (install via the installer
  or [manually](SETUP.md#install-the-lean-skill-manually)); no registry/marketplace package yet.
- **Rocq:** Rocq goal inspection lives in the separate, frozen
  [rocq-beam](https://github.com/ejgallego/rocq-beam) project.

## Direction

Near-term work is mostly about hardening and simplifying:

- keep the base `runAt` request small
- preserve strict per-request isolation
- reduce packaging and workspace rough edges
- publish a smoother distribution path, likely GitHub-backed install for Codex and plugin
  marketplace packaging for Claude
- improve stale-dependency handling, especially by moving structured stale-dependency metadata into
  Lean's native stale-dependency signal instead of broker-side reconstruction
- upstream structured JSON-RPC error data for Lean request failures, so plugin-level
  `contentModified` errors can carry machine-readable recovery fields such as
  `documentVersionMismatch` without requiring broker-side preflight rejection
- track an upstream Lean API improvement for a pure frontend readiness/reporting helper, close to
  `SnapshotTree.runAndReport` but returning the build-blocking decision and message counts without
  printing
- add richer MCP progress percentages or bounded work-unit totals if Lean exposes them; keep
  structured MCP log messages for incremental diagnostics rather than overloading progress
  notifications or the final tool result
- keep the `sync`, `refresh`, `save`, and `close-save` projections aligned as the canonical
  sync-result schema evolves
- keep Beam-daemon-side conveniences useful without turning them into a large public surface too early
- add a short comparison against Pantograph in the docs, to clarify where `runAt` fits among nearby Lean tooling
- keep cross-surface utility code such as root resolution and workspace-relative path derivation in
  shared Beam modules, not copied across CLI, broker, MCP, and test helpers

### Lean Support Window

The supported window is 4.34–4.37. Lean 4.33 is retired because its module writer can miss
late output errors before Beam copies the generated artifact. The validated 4.34.1 producer
checks stream failure after close. This correctness improvement satisfies the
[minimum-version change rule](COMPATIBILITY.md#raising-the-minimum-lean-version), which requires a benefit beyond
reduced CI time. Raising the minimum to 4.34 removes no existing production compatibility adapter.
Lean 4.34 and 4.35 still require the generated-C descriptor adapter in
`Beam/Broker/LakeSave.lean`. Its selection happens during elaboration, so removing it would not
eliminate per-request dispatch. That cleanup does not justify retiring the supported stable
releases.

The 4.37 default already receives upstream [timer/signal fixes](https://github.com/leanprover/lean4/pull/15523),
[type-class cache restoration fixes](https://github.com/leanprover/lean4/pull/15355), the
[UTF-8 conversion leak fix](https://github.com/leanprover/lean4/pull/15654), and a libuv process
runtime ([lean4#16418](https://github.com/leanprover/lean4/pull/16418)) whose spawn no longer
fails in a process holding many threads, without retiring older targets. A 4.37 minimum would
remove the `Child.pid` declaration and the earlier POSIX branch of `Beam/ProcessJob.lean` (see
[compatibility](COMPATIBILITY.md#current-targets)). Next opportunities are:

- use [`lake samply`](https://github.com/leanprover/lean4/pull/12545) for native executable profiles
  with demangled Lean names; this developer workflow does not require a higher product minimum
- evaluate [`String.fromUTF8Lossy`](https://github.com/leanprover/lean4/pull/15651) for preserving
  readable subprocess stderr around invalid UTF-8 bytes; direct adoption needs a 4.36 minimum,
  and this diagnostic improvement alone does not justify dropping the stable targets
- preserve the distinct-compiler coverage in `tests/save_olean_project` before reducing support to
  a single release line; custom, nightly, and rebuilt toolchains still need exact fingerprints and
  target-specific Lake helpers

Signal watcher teardown is an independent cleanup: `Signal.stop` already releases its pending
promise on 4.34–4.35, despite their stale API documentation. See the
[compatibility notes](DEVELOPMENT.md#active-leanlake-workarounds-and-shims) and the watcher lifecycle regression
in [`tests/py/test_cli_signals.py`](../tests/py/test_cli_signals.py). The process I/O APIs do not provide cancellable synchronous
pipe reads, so bounded stderr draining and process cleanup remain necessary.

## Release Priorities

Release work should stay conservative:

- keep the current `runAt`, `lean-beam`, and MCP surfaces small and documented
- keep CLI and MCP as thin projections over shared typed operation adapters
- keep supported Lean-toolchain and install behavior covered in CI
- take stability fixes when they materially improve release confidence
- defer broader dependency/readiness redesigns until Lean or Lake expose stronger primitives
