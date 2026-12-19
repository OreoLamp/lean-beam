# Broker Server Boundaries

Internal ownership, cancellation, process supervision, and save-readiness boundaries for
[Beam/Broker/Server.lean](../../Beam/Broker/Server.lean). For the abstract close-save reservation and
publication model, see [CLOSE_SAVE_MODEL.md](../CLOSE_SAVE_MODEL.md); for the public sync/save contract,
see [SYNC_AND_DIAGNOSTICS.md](../SYNC_AND_DIAGNOSTICS.md).

## Layer Responsibilities

The broker is not a raw LSP proxy. Responsibilities are split across four layers:

- **CLI** owns process identity: project-root detection, bundle selection, registry files,
  endpoint/root/generation validation, explicit session ownership, startup/shutdown, and
  control-directory locks.
- **Broker** owns request identity: workspace selection, backend session lifetime, request dispatch,
  cancellation, active-request bookkeeping, transport errors, and the LSP document mirror.
  Pure metrics structures and JSON encoding live in
  [Beam/Broker/Metrics.lean](../../Beam/Broker/Metrics.lean).
- **LSP server and plugin** own Lean semantic facts: elaboration, diagnostics, progress, goals,
  `runAt` execution, direct imports, save readiness, and save artifact generation.
- **Lake** owns build graph and trace semantics; broker code may preflight and translate Lake outcomes,
  but daemon paths must not enter Lake APIs that can terminate the process.

## Admission, Cancellation, And Teardown

`ServerRuntime.dispatchRequestWithHandle` is the asynchronous admission boundary for in-process
consumers such as MCP. It validates routing invariants, registers the request's active identity,
exposes one opaque `RequestHandle`, and unregisters it on exit. A handle uses a per-admission token
and becomes inert after its lexical scope, even if a later request reuses the same client request ID.
Ordinary daemon/CLI dispatch uses `ServerRuntime.dispatchRequest`.

An accepted cancel decides the answer. Marking and unregistering share the registry's lock, so after a
request unregisters `answerAfterCancel` sees every cancel that was accepted and answers
`requestCancelled`, even if Lean had already finished. `Op.commitsChange` lists the exceptions: saves,
closes, and workspace changes check the flag themselves up to their commit and then report it.
Pending LSP requests retain the same identity, and `RequestCancellation.backendFailure` gives a
cancelled save or close `requestCancelled` over a concurrent backend failure. File progress is kept.

After initialization, `sessionReaderLoop` is the backend session's only stdout reader. Shutdown replies
use the same pending-request store and reader loop; do not add a second direct stdout read.

`ServerRuntime.close` is the shared runtime teardown boundary: it closes admission, marks every
admitted request for cancellation, shuts down backend sessions to unblock pending work, waits for all
admitted dispatch scopes to unregister, and performs a final backend sweep. Concurrent and repeated
callers share the same result and first typed `IO.Error`.

## Backend Process Supervision

Each backend has one shared `BackendProcess` owner that serializes child observation and termination
and retains the first exit or wait failure. Reader failure, request-time cleanup, and runtime close
must use that owner; session copies never wait on or signal the raw child directly.

- `BackendObservation.waitFailed` stops further raw operations through the owner without confirming
  exit; `BackendTermination` distinguishes confirmed exit from unconfirmed termination.
- Cleanup observes the owner before attempting the graceful LSP `shutdown`/`exit` handshake; only a
  successful reply permits `exit` and a bounded wait before forced termination (`IO.Process.Child.kill`).
- Pending-request registration and terminal channel closure share one mutex; reader failure closes
  admission and settles all admitted requests after bounded cleanup, retaining the original typed
  failure.
- A newly spawned backend remains provisional until its 30-second initialization response arrives and
  the broker sends `initialized`; any startup failure terminates it before returning.

## Target Lake Helpers And Owned Processes

Target-built Lake helpers evaluate project configuration outside the frontend's Lean runtime. Loading
the server environment and preparing a save have no fixed response deadline; both observe the broker
request's cancellation flag. Request and response JSON use a private temporary directory with atomic
response publication; project stdout/stderr do not carry protocol data.

- A cold Lake load currently holds the broker state mutex; removing its deadline does not provide
  concurrent workspace loading.
- Helper completion retains the typed operation result, process-job cleanup, temporary-directory
  cleanup, and output-capture cleanup separately. Any cleanup failure turns the result into
  `internalError` (`helperCleanupFailed`) while preserving the original operation outcome.
- Beam launches each target Lake helper and foreground-owned daemon via `Beam.OwnedProcess.spawn`
  (POSIX `posix_spawn` new session/process group + `waitid(WNOWAIT)` / group kill / `waitpid`;
  Windows `CreateProcessW` into a kill-on-close Job Object).

## Save Traces, Ordered Snapshots, And Readiness Authority

The broker finalizes save traces after the artifact worker acknowledges completion: it hashes private
outputs, fills output descriptors in target-prepared metadata, and writes the fresh private candidate
before canonical promotion via the publication plan.

Request orchestration reads source files, updates the LSP mirror, waits for diagnostics/progress
barriers, queries the backend, and shapes responses. Keep these boundaries explicit:

- **Save readiness is a backend/LSP verdict.** Do not rebuild or override save readiness from progress,
  diagnostic counts, or broker bookkeeping. Strong batch-only `moreLeanArgs` are rejected with
  `saveUnsupportedSetup`.
- **Saved environments are server snapshots**, not fresh batch elaborations. See
  [SYNC_AND_DIAGNOSTICS.md](../SYNC_AND_DIAGNOSTICS.md#development-checkpoints-and-batch-validation).
- **Ordered file snapshots (`FileSyncSnapshot` / `syncSnapshotSeq`)** prevent pre-LSP races: handlers
  reserve a sequence number under the broker mutex, read and hash outside the mutex, and ignore stale
  reads if a newer snapshot was already applied.
- **`fileProgress` is a barrier input only** for operations defining a diagnostics/save barrier
  (`sync`, `refresh`, `save`, `close-save`), never a general semantic-ready signal or save-readiness
  authority.
- Readiness response shaping lives in [Beam/Broker/Readiness.lean](../../Beam/Broker/Readiness.lean).
