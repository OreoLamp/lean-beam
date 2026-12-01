# CLI Usage

Day-to-day usage manual for the `lean-beam` CLI wrapper. For first-time installation, toolchain selection, and MCP client registration, see [SETUP.md](SETUP.md); for upgrades, `doctor`, session recovery, and pruning, see [MAINTENANCE.md](MAINTENANCE.md).

## Use Beam From A Lean Project

Move to the Lean project you want to work on and check the resolved setup:

```bash
cd /path/to/lean/project
lean-beam doctor
```

Opening or syncing a Lean file can run Lake's dependency setup. If imported modules are stale, Lake
may build them before Lean elaborates the file. A request for one file can therefore consume
build-like CPU, memory, and time. Avoid overlapping this preparation with another heavy build when
resources are limited. Before an external build, establish completed session cleanup as described
in the [local batch-build procedure](../skills/lean-beam/references/workflow-details.md#before-a-local-batch-build).
Cancelling the client does not establish that dependency preparation has stopped.

Command positions use 1-based line numbers and 0-based UTF-16 code-unit character offsets.
To probe a tactic replacement, select its first character after indentation
to use its before-state. See [Position Semantics](../skills/lean-beam/references/workflow-details.md#position-semantics)
for the argument order and a before/after example.

`lean-beam doctor` inspects session state, recovery details, and recent daemon incident paths before
inspecting Lean setup. The default is a text report: success goes to stdout; a failure and its
partial session context go to stderr. Use `lean-beam doctor --json` for one JSON response on stdout,
with successful checks in `result.diagnostics` or failure context in `error.data.diagnostics`.
JSON mode does not repeat inspection failures on stderr. Pass `--root PATH` to inspect a
known directory after its Lean project markers disappear, and `--session-dir PATH` when the session
uses a separate control directory. Inspection preserves the session descriptor and incident files
and does not start a session or build a bundle.

Start one foreground owner for the wrapper session and keep it running. In another terminal or agent
process, ask questions against saved Lean files in that project:

```bash
# terminal/session 1
lean-beam serve

# terminal/session 2
if update_json="$(lean-beam update "Foo.lean")" &&
   version="$(printf '%s\n' "$update_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["version"])')"; then
  printf '%s\n' "$update_json"
  lean-beam hover "Foo.lean" "$version" 10 2
  lean-beam definition "Foo.lean" "$version" 10 2
  lean-beam goals before "Foo.lean" "$version" 10 2
  lean-beam run-at "Foo.lean" "$version" 10 2 "exact trivial"
else
  printf '%s\n' "$update_json"
fi
```

Replace `Foo.lean` and the coordinates with a saved file and position in your project.
The guard prints `update`'s reply in both cases and skips probes if `update` or version extraction
fails. Read its stderr diagnostic first.

The `python3` line extracts `result.version` for shell examples. You can also copy that version
number from the printed `lean-beam update` JSON.

Keep this owner running for the remaining CLI examples. When finished with Beam, interrupt the
foreground owner or run `lean-beam --root ROOT stop` through the same
installation and session selection. `stop` acknowledges a shutdown request; confirm completed
cleanup with the owner or supervisor before starting a replacement or an external build.

Beam reads the saved file on disk, not unsaved editor buffers. After a real source edit, save the
file normally and then update or sync that workspace module before trusting later probes:

```bash
lean-beam update "MyPkg/Sub/Module.lean"
lean-beam sync "MyPkg/Sub/Module.lean"
```

For multiline tactics at a tactic position, pass the text on stdin:

```bash
printf '%s\n' 'skip' 'skip' |
  lean-beam run-at "Foo.lean" "$version" 10 2 --stdin
```

Read those commands like this:

- `lean-beam update` opens or updates the broker's LSP mirror and returns the current document
  version without waiting for diagnostics
- `lean-beam run-at` tries speculative Lean text without editing the file
- `lean-beam sync` waits for diagnostics/readiness after a real saved edit
- `lean-beam refresh` reads saved source before reopening the tracked document for fresh diagnostics;
  see the [refresh contract](SYNC_AND_DIAGNOSTICS.md#command-model)
- `lean-beam save` checkpoints one synced workspace module; it does not validate downstream importers
- `lean-beam doctor` explains toolchain support and runtime bundle selection

Tactic probes through the CLI or MCP cannot introduce local `let rec` definitions, even valid ones.
Save the complete enclosing theorem or definition and sync to check it, then use the returned
version for later probes; edits invalidate existing handles. A speculative check of one complete
declaration at a command position uses Lean's normal termination checks. See the skill's
[local recursion workflow](../skills/lean-beam/references/lean-run-at-semantics.md#5-introducing-local-recursion-in-a-tactic-probe).

Position and range probes are version-bound. Use the `version` returned by `lean-beam update` or
`lean-beam sync` for `run-at`, `hover`, `signature-help`, `definition`, `references`,
`document-symbols`, `goals`, and `todo`. Workspace symbol queries are workspace-scoped and do not
take a file version. If Beam reports `contentModified`, update or sync the file again and retry
with the accepted current version rather than guessing.

Useful follow-up commands:

```bash
lean-beam open-files
lean-beam refresh "MyPkg/Sub/Module.lean"
lean-beam save "MyPkg/Sub/Module.lean"
```

`lean-beam open-files` reports only documents tracked by the current project daemon. Each file's
`disk_status` is `matches_tracked`, `differs_from_tracked`, `missing`, or `unknown`, comparing the current
on-disk source with the broker's tracked text. `checkpointed` means this daemon recorded a successful
`lean-beam save` for that tracked version and the source still matches. It does not revalidate Lake
artifacts or predict whether another save will succeed; `lean-beam save` is authoritative for those
checks.

The `open-files` result contains `session.active` and `session.files`. The workspace result from
`lean-beam stats` also has a single `session` object, plus `metrics` for operation counters retained
across Lean server session restarts. Workspace identity and root appear on the enclosing result;
an active stats session adds only `epoch` and `open_doc_count` to `active`. Resetting or recreating the
workspace starts fresh counters, as does restarting the daemon.

The running Lean server and existing file workers are not guaranteed to pick up Lake workspace
configuration changes. After editing a lakefile, manifest, package override, `lean-toolchain`, Lean
options, plugins, or dynamic libraries, stop the original owner through its original installation
and session selection and confirm completed cleanup. Start the replacement owner with an
installation containing the project's selected target; a toolchain change may require a different
bundled installation. See [toolchain changes](MAINTENANCE.md#changing-the-project-toolchain).
`lean-beam refresh` reopens a file within the current server and is not sufficient for this case.

### Work Across Files

Suppose `MyPkg/A.lean` imports `MyPkg/B.lean`, and both belong to the current Lake workspace.
After editing and saving `B.lean`, checkpoint it before refreshing an already-open `A.lean`.
Use the same CLI installation, root, and session selection throughout. The commands below run
from that project root; for bundled Beam, keep the `elan run SELECTOR` prefix.

Run each step separately and inspect its result before continuing. Stop if a step fails; do not
append a build command to bypass a failed save or refresh.

| Step | CLI | MCP |
| --- | --- | --- |
| Check the saved dependency and require `readiness.save_ready` | `lean-beam sync MyPkg/B.lean` | `lean_sync` with `path: "MyPkg/B.lean"` |
| Checkpoint that dependency | `lean-beam save MyPkg/B.lean` | `lean_save` with the same path |
| Reload the importer's saved source and imports | `lean-beam refresh MyPkg/A.lean` | `lean_sync` with `path: "MyPkg/A.lean"` (auto-refreshes after Beam saves a direct import; pass `refresh: true` to force) |

Every MCP call must use the same `workspace: {"root": "/absolute/path/to/project"}`. MCP saves and
refreshes must run through that server's tools; starting a CLI daemon does not repair its workspace.
After refresh succeeds, inspect the importer's diagnostics and readiness and use its returned
`version` for subsequent probes (`result.version` on CLI, `structuredContent.version` on MCP).
If you edit the importer too, save its source before refreshing it and checkpoint it when needed.

This updates the chosen modules; it does not validate every transitive importer. Apply the same
order to other affected files you intend to use. For full project evidence, follow the
[batch-build procedure](../skills/lean-beam/references/workflow-details.md#before-a-local-batch-build)
after confirmed cleanup. For a blocked barrier, follow the
[dependency recovery guidance](SYNC_AND_DIAGNOSTICS.md#failures-and-recovery) instead of
repeating probes against retained state.

### Batch Builds And Proof Confirmation

`lean-beam save` is an inner-loop development checkpoint from Lean's accepted server state. It
includes structured Lake options, dynamic libraries, and plugins already applied by the file worker
and avoids repeated module builds. Modules with batch-only `moreLeanArgs` fail with
`saveUnsupportedSetup`; move shared `-D` settings to `leanOptions`, or use `lake build` when the
arguments are intentionally batch-only, after stopping the session and confirming cleanup. A
successful checkpoint is normally sufficient for local development, so do not run a clean build
after every Beam loop. At the end of the development loop,
use a successful CI `lake build` from a clean checkout or clean Lake build directory as
batch-build evidence.

If no successful clean CI result is available, or when investigating code that may observe server
mode, use the [local batch-build procedure](../skills/lean-beam/references/workflow-details.md#before-a-local-batch-build)
once. It requires confirmation from the original owner or supervisor that the owner and all
producers completed cleanup before cleaning or building. If cleanup is pending, failed, or
unconfirmed, stop and coordinate.

This is a completion fallback, not a step after every Beam checkpoint. The exact checkpoint
contract and the distinction between the inner loop and batch builds live in
[SYNC_AND_DIAGNOSTICS.md](SYNC_AND_DIAGNOSTICS.md#development-checkpoints-and-batch-validation).

Independent proof confirmation needs a separate trusted challenge and checking environment; follow
[trust and proof confirmation](../skills/lean-beam/references/trust-and-validation.md).

Detailed Lean workflow guidance lives in
[../skills/lean-beam/SKILL.md](../skills/lean-beam/SKILL.md).

### CLI Output And Lifecycle Reference

`lean-beam serve` is the only wrapper command that starts a project session. Its
loading notice goes to stderr. While preparation is pending, elapsed waiting messages appear at
five-second intervals and follow the normal progress setting: enabled on a terminal, forced with
`BEAM_PROGRESS=1` when stderr is
redirected, or disabled with `BEAM_PROGRESS=0`. These messages report liveness, not a percentage.
The running-session JSON appears on stdout only after preparation completes.

The helper forwards output from Lake configuration evaluation, dependency cloning, and save
preparation to CLI stderr while it runs. Lake logger entries use its normal `info` threshold;
trace entries such as raw git commands are hidden. Direct stdout/stderr fragments need no newline.
Dependency module builds use the existing diagnostic channel. Lean can buffer
`run_cmd` output as messages until the command returns; those messages appear when Lean releases
them. `BEAM_PROGRESS=0` disables Beam's elapsed waiting messages; it does not suppress Lake output.
Waiting reminders pause while output is arriving, resuming after five seconds of silence.
Pending text uses a 256 KiB buffer with at most 256 chunks. Bursts can exceed the capacity of the
daemon-to-CLI path even when stderr goes to a file. Beam drops the oldest pending text, prints
`beam: earlier workspace output omitted` on its own line, and skips the truncated line's remainder
through the next newline. Normal completion retains the bounded tail; cancellation discards
pending optional output. No transcript file is created.

The foreground owner handles Ctrl-C and, on POSIX, SIGTERM and SIGHUP from acquisition through
cleanup. A signal received during startup remains latched; repeated signals do not bypass cleanup.
Cancellation observed before readiness exits nonzero without publishing a running-session response.
These handlers override an inherited ignored SIGHUP, including from `nohup`. Shutdown is cooperative:
lock/readiness waits observe the stop when they return, and blocked synchronous output or filesystem
operations can delay cleanup. Attached commands handle the first Ctrl-C while awaiting a request;
another Ctrl-C can terminate a blocked client. Their TERM/HUP dispositions remain inherited, and
completed response output uses the default Ctrl-C action.

Help, version reporting, `doctor`, `status`, and `prune` can run without a live owner.
MCP clients do not need a separate holder; the stdio MCP process owns its runtime session.
For alternate session directories, status details, and abnormal-exit recovery, see
[Sessions And Recovery](MAINTENANCE.md#sessions-and-recovery).

Machine clients should pass an explicit `--root` and invoke the typed wrapper operations. Ordinary
operation failures print one `{ "ok": false, "error": { "code": "...", "message": "..." } }` response on
stdout and a concise diagnostic on stderr. Broker error codes, typed error details, and
`document_progress` are presented in the shared CLI/MCP output shape.
Local CLI codes include `setupError`, `brokerUnavailable`, `noLiveSession`,
`sessionRecoveryRequired`, `sessionShutdownUnconfirmed`, `sessionInstallationMismatch`,
`sessionUnresponsive`, and `internalError`.
Local argument echoes use bounded previews. `error.data.argument` identifies the field, an escaped
preview, and `omitted_chars`; individual argument previews retain at most 128 Unicode characters.
Generic usage-message previews retain at most 512 characters. CLI error diagnostics escape terminal
control characters. Local remedies appear in `error.data.remedy_command` as an object with `executable` and
`arguments`. Execute `[executable, *arguments]` directly with shell parsing disabled; retain the
argument order and exact values. `error.data.recovery_command` has the same shape for a conditional
recovery step. Neither value establishes that recovery is safe.

Execute only a command that matches the intended action, after independently satisfying any
`recovery_precondition` and cleanup requirements. `remedy_command` itself may select recovery;
its presence is not permission to recover. For example, in Python:

```python
# First establish the action's intent and any recovery/cleanup prerequisites.
command = error["data"]["remedy_command"]
subprocess.run([command["executable"], *command["arguments"]], check=True)
```

Terminal diagnostics derive a human command display from that object: POSIX shell syntax on
Linux/macOS and PowerShell syntax on Windows. Control-bearing values are escaped for display;
execute the JSON argument vector, not the escaped display. Standalone installer remedies explicitly
invoke Bash and remain subject to the checkout installer's platform requirements.
`sessionRecoveryRequired` includes the recorded `generation` when known, plus a
`recovery_precondition`: independently verify that the matching owner, daemon, and all other
producers have stopped.
An unavailable endpoint does not prove that they have stopped. Invalid descriptors require
operator diagnosis; no generation or recovery command is invented for them.
Their errors include `root`, `session_dir`, and `descriptor_path` in `error.data`, identifying the exact
record to preserve and, only after the cleanup prerequisite is established, archive as an operator.
When an attached command finds that the recorded session configuration differs from its required configuration,
`setupError` gives `stop` through the owning installation's absolute `bin/lean-beam` executable
(`lean-beam.exe` on Windows). `installation_root` identifies that installation; execute the exact
`remedy_command` rather than selecting another executable from `PATH`. `recovery_precondition`
requires waiting for every producer to stop before starting `serve` again. A configuration-hash
mismatch does not identify which setting changed. An attempted `stop` or `recover` from another
installation returns the typed `sessionInstallationMismatch` with the same attempted command and
generation through the owning installation. Recovery first checks the supplied generation against
the descriptor: a mismatch returns `invalidParams` (exit `2`) with the recorded `generation`,
without suggesting a command. The recorded generation is diagnostic context. Do not automatically
substitute it and retry: confirm the intended generation and independently verify that its owner,
daemon, and every other producer have stopped. A matching generation still requires the owning
installation before any endpoint probe or recovery mutation. If the owning installation's executable
was pruned, interrupt the original foreground owner or use its supervisor to finish cleanup.
Invalid descriptors give `sessionRecoveryRequired` when they block serving, attachment, or stop.
Explicit `recover` instead gives `setupError`: recovery cannot admit an undecodable record as an
owned generation. Both exit `1` and carry the same descriptor path and `recovery_precondition`;
neither code authorizes archiving it before producer settlement.
`doctor` retains structured failure data when it adds diagnostic lines.
Unexpected IO faults use `internalError`, rather than being classified as invalid arguments.

Broker frames have a 16 MiB encoded-body limit. A result rejected by this limit before writing
its frame returns `internalError` when the error reply fits; the shared session remains available.
This delivery failure carries `error.data.operation_may_have_completed: true`: it does not undo
effects such as a committed save. Initial-request read and validation failures carry no such claim.
Inspect the current state before retrying an operation that may have effects. Once writing a frame
has begun, a send failure instead closes that connection because another reply could corrupt it.

If a request send has begun and the CLI loses the reply, its existing error code is retained and
`error.data.operation_may_have_completed` is `true`. This includes partial-send interruption; it does
not establish producer settlement. Inspect the current state before deciding whether to issue a
new request. Beam does not automatically replay the operation or promise that repeating it is safe.
A rejected or missing generation greeting precedes sending the request and carries no such claim.
If a complete broker response was received before a stream callback failed, it is retained in
`error.data.operation_response` instead of being replaced by an unknown outcome. Its contained
broker response keeps its raw shape.

While waiting for a broker response, the CLI treats streamed progress, diagnostics, and Lake
output on stderr as best effort. If a write or flush fails, the CLI continues waiting and reports
the request outcome on stdout. It tries one warning if stderr becomes writable again; the display
failure alone does not cancel the request or change its exit status. A blocked write can still delay
completion, as described above.

The foreground `serve` owner's loading and serving notices use ordinary stderr writes. A failure
writing those notices can stop the owner; if readiness was already printed, it is not replaced by
another JSON response.

Final JSON output is required. If its write or flush fails, the CLI exits nonzero and does not append
a replacement JSON response: stdout may already contain part or all of the original response. This
output failure does not undo the operation. Inspect the current state before repeating a save.

| Exit status | Meaning |
| --- | --- |
| `0` | Completed command, explicit help, or version; inspect `result.success` for speculative Lean results. |
| `1` | Broker, setup, session recovery, transport, or unexpected internal failure. |
| `2` | Local argument/input error (`invalidParams`), with short relevant usage on stderr. Empty invocation is an error. |
| `3` | No live wrapper owner (`noLiveSession`); the error gives the exact `serve` command to keep running. |
| `130` | Request interruption (`requestCancelled`); this does not establish that the producer has stopped. |

`--text-file` and `--handle-file` must resolve to regular files; ordinary symlinks to regular files
are allowed. Directories, devices, FIFOs, and symlink loops observed during admission are local
input errors (exit `2`). This check inspects the named target before opening it; a concurrent path
replacement can still affect the later read. Use `--stdin` or the handle input `-` for streaming. These inputs read to EOF before broker request
handling starts. On POSIX, SIGINT during that input phase uses the inherited signal disposition
and can exit with shell status `130` without JSON. Structured `requestCancelled` responses apply
to the later broker-request phase.

A returned broker success remains success even if a signal arrives afterward. Once foreground
`serve` has printed readiness, cooperative owner shutdown exits successfully; a later owner fault
reports on stderr and exits nonzero without replacing that readiness response. Help, version,
`doctor` without `--json`, and `prune` use text, including errors on stderr. Check both the exit
status and the command's output contract. Use MCP for structured live progress and diagnostics;
Beam does not expose its raw port,
session capability, or generic broker request record as an installed client interface.

