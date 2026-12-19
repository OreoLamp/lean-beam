# Development

Architecture map, cross-cutting internal invariants, and active Lean/Lake shims for contributors and
agents. For product priorities and guardrails, see [AGENTS.md](../AGENTS.md); for code quality, test
design, and review standards, see [QUALITY_AND_REVIEW.md](QUALITY_AND_REVIEW.md); for the full
documentation map, see [INDEX.md](INDEX.md#documentation).

## Code Organization

- `Beam.LSP`: Lean LSP server plugin (`$/lean/runAt`, `$/lean/goals*`, `$/lean/todo`, `$/lean/search`,
  save readiness/artifacts, diagnostics barrier).
- `Beam.Broker`: multi-workspace broker runtime, LSP document mirror, cancellation, and save
  publication.
- `Beam.Cli`: `lean-beam` wrapper, foreground daemon lifecycle, `doctor`, and `prune`.
- `Beam.Mcp`: `lean-beam-mcp` stdio server, projection, plain-text renderer, and admission/output
  coordination.
- `Beam.Installation` / `Beam.Install`: shipped installation reader vs source-side `beam-install-runtime`
  (never imported by shipped executables).
- `skills/lean-beam`: installed agent workflow skill and references.
- `tests`: Lean unit tests, LSP scenario tests, wrapper/save/MCP integration suites.

### Focused Internal Contracts

Each large subsystem owns its own internal contract doc:

- [internals/BROKER.md](internals/BROKER.md): broker layer boundaries, admission/cancellation,
  backend process supervision, target Lake helpers, ordered snapshots, and readiness authority.
- [internals/WRAPPER_SESSION.md](internals/WRAPPER_SESSION.md): CLI session descriptors,
  control-directory permissions, foreground ownership, recovery fences, and CLI module map.
- [internals/MCP_INTERNALS.md](internals/MCP_INTERNALS.md): MCP module ownership, projection/dispatch
  boundaries, stdio coordination invariants, and internal broker stream contract.
- [MCP_TRANSPORT_CONTRACT.md](MCP_TRANSPORT_CONTRACT.md): MCP admission pools, output budgets,
  backpressure, and EOF teardown.
- [CLOSE_SAVE_MODEL.md](CLOSE_SAVE_MODEL.md): exclusive close-save reservation and checkpoint
  publication model.

## Lean LSP Request Families

[Beam/LSP/Plugin.lean](../Beam/LSP/Plugin.lean) stays a thin registration module. Each request family
owns its method constants, JSON payload types, handler, and request-local helpers:

- [Beam/LSP/RunAt.lean](../Beam/LSP/RunAt.lean): `$/lean/runAt`, `$/lean/runWith`, `$/lean/releaseHandle`
  (handle state under [Beam/LSP/RunAt](../Beam/LSP/RunAt))
- [Beam/LSP/Goals.lean](../Beam/LSP/Goals.lean): `$/lean/goalsAfter`, `$/lean/goalsPrev`
- [Beam/LSP/Todo.lean](../Beam/LSP/Todo.lean): `$/lean/todo`
- [Beam/LSP/Search.lean](../Beam/LSP/Search.lean): `$/lean/search`
- [Beam/LSP/Save.lean](../Beam/LSP/Save.lean): save-readiness helpers and artifact requests
- [Beam/LSP/DiagnosticsBarrier.lean](../Beam/LSP/DiagnosticsBarrier.lean): broker-only diagnostics
  barrier returning direct imports and save-readiness metadata

Use `Beam.LSP.Lib.*` only for helpers shared across multiple families (position conventions in
[Position.lean](../Beam/LSP/Lib/Position.lean), request hygiene, proof-state projection,
unfilled-placeholder lookup, diagnostics compatibility).

## Cross-Cutting Invariants

- **Document acceptance:** `DocState` and `DocumentBasis` are constructed only by document acceptance;
  pending requests carry an internal `DocumentRef` (runtime, session, URI, basis) and validate
  ownership under the state lock before mutating state.
- **Public positions:** Internal LSP code uses 0-based lines and 0-based UTF-16 characters; every
  public surface converts through [Beam/LSP/Lib/Position.lean](../Beam/LSP/Lib/Position.lean)
  (1-based lines, 0-based UTF-16 characters).
- **Daemon runtime safety:** Daemon/importable broker code embeds Lean/Lake as libraries and must
  never call exit-capable Lean/Lake APIs (such as `runBuild` with `noBuild := true` or
  `Lake.loadWorkspace` with `updateToolchain := true`). Broker code builds Lake's `LoadConfig` only
  through `brokerLoadConfig` in [LakeEnv.lean](../Beam/Broker/LakeEnv.lean), whose theorem keeps the
  toolchain fixed. Guarded by the `daemon-safety` check in
  [tests/beam_test/lint.py](../tests/beam_test/lint.py).
- **Task priority:** Blocking or long-lived I/O tasks (pipe readers, client handlers, signal watchers,
  streaming loops) must not hold Lean's bounded worker pool, so every task starts through
  `Beam.dedicatedTask` in [Task.lean](../Beam/Task.lean). Guarded by the `task-priority` check in
  [tests/beam_test/lint.py](../tests/beam_test/lint.py). A task that waits on pool work must settle
  before `main` returns; the daemon joins its connection handlers for this reason.
- **Locking and teardown:** Never hold `ServerRuntime.state` across backend shutdown — detach
  sessions under the lock and terminate them afterward. Note that cold Lake configuration loading and
  backend initialization still currently hold the broker state lock, and `ServerRuntime.saveMutex`
  serializes a runtime's saves across its workspaces.
- **Transactional I/O:** Use `Beam.Transaction.run` for prepared rollback and commit-cleanup actions;
  see [CLOSE_SAVE_MODEL.md](CLOSE_SAVE_MODEL.md#publication-implementation).
- **Executable linking:** `beam-cli`, `beam-daemon`, and `lean-beam-mcp` link via Lake's
  `moreLinkLibs`/`Dynlib` using `beamSharedRuntime` and `beamSharedRuntimeFiles` in
  [lakefile.lean](../lakefile.lean). Unix binaries use `../lib/lean`; Windows loads DLLs beside each
  executable.

## Installation Admission And Workspace Ownership

- `beam-install-runtime` constructs and qualifies each target from a fresh source copy, then hashes
  every staged file once into an immutable manifest; a failed build discards staging and preserves
  `current`.
- [Beam/Installation/Lookup.lean](../Beam/Installation/Lookup.lean) anchors each running process to
  its concrete installation and startup record. Normal execution performs exact local membership
  lookup and never runs candidate compilers, calls Elan, downloads, or builds missing targets.
- Standalone external SDKs are checked lazily on selection; removing an unrelated external SDK does
  not break identity reporting or healthy targets.
- Local Elan aliases must be actual links (POSIX `lstat`, Windows reparse tag) and take precedence
  over exact installed descriptors.
- Changing project toolchain selection requires dropping and recreating that workspace; replacing the
  process's installation record requires restarting the process.

## Active Lean/Lake Workarounds And Shims

Exact validated Lean toolchains live in [validated-lean-toolchains](../validated-lean-toolchains),
and release-line admission lives in [compatible-lean-release-lines](../compatible-lean-release-lines).
Lean v4.34 is the minimum supported release. Delete workarounds once all supported SDKs provide native
support:

- **Native owned launcher** (`Beam/Native/process_job.c`, `Beam/ProcessJob.lean`): temporary native
  dependency for POSIX session/process-group teardown and Windows kill-on-close Job Objects until
  upstream Lean exposes equivalent primitives.
- **Process runtime selection** (`Beam/ProcessJob.lean`): `runtimeReapsChildren%` selects Lean's
  `tryWait`/`kill` on 4.37's libuv runtime, which reaps children itself, and the native non-reaping
  POSIX path on 4.34–4.36.
- **`lake setup-file` progress matching** (`Beam/Broker/SyncSaveSupport.lean`): matches Lean's
  synthetic info-diagnostic text (such as `✔ [1/2] Built ...`) until Lean exposes typed setup
  progress.
- **Import-basis fingerprinting** ([Beam/LSP/ImportBasis.lean](../Beam/LSP/ImportBasis.lean),
  [#370](https://github.com/leanprover/lean-beam/issues/370)): fingerprints Lake traces of loaded
  imports and refuses `save` with `saveImportsChanged` when they drift, until file workers retain
  their loaded import artifacts.
- **Lake output descriptor compat** (`Beam/Broker/LakeSave.lean`): `mkModuleOutputDescrsCompat`
  bridges `c` (4.34–4.35) vs `c?` (4.36+).
- **UV signal teardown** (`Beam/Cli/Broker.lean`): stops watchers with `Std.Internal.UV.Signal.stop`
  without an extra `cancel`; Lean 4.34–4.35 retain an upstream one-shot teardown race fixed in 4.36+.
