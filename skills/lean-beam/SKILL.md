---
name: lean-beam
description: Work on external Lean projects through the installed `lean-beam` wrapper or MCP server, using speculative checks and zero-build module checkpoints instead of repeated inner-loop builds.
---

# Lean Beam

Beam provides speculative Lean probes in the real module environment and zero-build module
checkpoints. This skill is Lean-only.

Use the MCP tools or CLI, not raw LSP. MCP owns its sessions; do not start `lean-beam serve` for
MCP calls. Bundled CLI examples need `elan run SELECTOR lean-beam` instead of bare `lean-beam`;
see [installation](references/setup-and-recovery.md#installation).

## CLI Session (CLI only)

```bash
lean-beam serve                 # keep this owner running
lean-beam --root ROOT stop      # or interrupt it when finished
```

- CLI document commands attach to a live `serve` owner and never start one implicitly. `doctor`,
  help, and version inspection run without an owner.
- In a read-only or sandboxed tree, set `BEAM_SESSION_ROOT` to a writable directory.
- After configuration changes, stop the owner (CLI) or call `lean_drop_workspace` (MCP), confirm
  cleanup, then start fresh; `refresh` does not restart the server.

## The Edit Loop

CLI responses put JSON fields in `result` (failures in `error.data`); MCP tool responses return
compact plain text in `content[0].text` (`v<N>` + `key: value` headers and `[section]` blocks;
failures set `isError: true` with `error: <code>` and `message: ...`).

Beam reads saved `.lean` source and never edits it.

1. Edit and save the `.lean` file with your own tools.
2. Call `lean_sync` (CLI: `lean-beam sync Foo.lean` or `lean-beam update Foo.lean`) to load the
   saved file and get `version` and `readiness.save_ready`.
   - On MCP, read queries (`lean_run_at`, `lean_goals`, `lean_hover`, `lean_definition`,
     `lean_references`, `lean_todo`, `lean_search`) also accept an omitted `version` to sync
     on-disk text automatically and return `version`; pass `version` during multi-step positional
     work to guard against concurrent edits.
3. Probe with `lean_run_at`, `lean_goals`, `lean_search`, `lean_hover`, `lean_todo`, etc.
4. Optionally call `lean_save` (CLI: `lean-beam save MyPkg/Sub/Module.lean`) to checkpoint a
   synced workspace module.

```bash
# CLI example
version="$(lean-beam update Foo.lean | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["version"])')"
lean-beam goals before Foo.lean "$version" 10 2
lean-beam run-at Foo.lean "$version" 10 2 "omega"
printf 'first | omega | simp\n' | lean-beam run-at Foo.lean "$version" 10 2 --stdin
lean-beam sync Foo.lean            # errors stream on stderr; add +all-diagnostics for warnings
lean-beam save MyPkg/Sub/Module.lean
```

- Never guess a `version` — use the latest returned by `lean_sync` / `update` or omit it on MCP
  read queries.
- Cancellation is soft: interrupting or cancelling does not prove backend work has stopped or undo
  committed effects. Do not remove temporary files solely because the client exited.
- After `lean_save` updates a direct dependency, `lean_sync` on an importer auto-refreshes once; pass
  `refresh: true` (CLI: `lean-beam refresh`) to force a reload explicitly.
- `save` checkpoints only that module. It does not validate importers or catch transitive stale
  chains (`A ← B ← C`) automatically, and records the server's environment. A failed or cancelled
  save can still have committed a checkpoint; inspect `error.data` / error output before recovery.
  See [troubleshooting](references/troubleshooting.md#sync-and-save-failures).
- On MCP, idle workspaces (default 5 min TTL, max 3 LRU) and idle open docs (max 8 per workspace)
  are evicted automatically. The next call reopens them from disk at the cost of a re-elaboration;
  versions you hold stay valid for unchanged text.

## Choosing A Tool Or Command

| Need | MCP tool | CLI command |
|---|---|---|
| Sync file & check readiness | `lean_sync` (`refresh`, `diagnostics: "all"`, `compact: true`) | `sync`, `refresh`, `update` |
| Try Lean text without editing | `lean_run_at` (`profile: true`) | `run-at FILE VER LINE CHAR TEXT` (`--stdin`, `--profile`) |
| Proof state at a tactic | `lean_goals` (`mode: "before" \| "after"`) | `goals before\|after FILE VER LINE CHAR` |
| Search declarations in scope | `lean_search` (`query`, `module_prefix`, `kind`, `limit`) | — |
| Sorries, holes, goals, code actions | `lean_todo` (`start_line`/`end_line` or char range) | `todo FILE VER [SL SC EL EC]` |
| Type and docs at a position | `lean_hover` | `hover`, `signature-help` |
| Definitions & references | `lean_definition`, `lean_references` (`limit`) | `definition`, `references`, `document-symbols`, `workspace-symbols` |
| Checkpoint one synced module | `lean_save` | `save`, `close-save` |
| Close doc / evict workspace | `lean_close`, `lean_drop_workspace` | `close`, `stop` |
| Server identity / CLI utilities | `beam_version` | `open-files`, `doctor`, `stats`, `feedback-report`, `run-at-handle`, `run-with`, `release` |

- `lean_sync` attaches enclosing declaration names (`in \`decl\``) to diagnostics; pass
  `compact: true` for first-line headlines when triaging many errors.
- `lean_todo` resolves up to 5 lazy code actions in-band and returns compact `{title, edits}`.
  Code actions require a range (whole-line `start_line`/`end_line` or 4-field char range) and run
  on the command at the range end; an empty result does not establish completeness.
- `lean_references` defaults to `limit: 50` (max 200), sorting the requested file first and
  reporting the full count and `truncated: true` when cut.
- CLI handles (`run-at-handle`, `run-with`, `release`, `lean-beam-search`) are pre-stable and
  invalidated by edits to the same document, close, or server restart.

## run-at Rules

`run-at` means "try this Lean text here", not "edit the file here".

- Lines are 1-based; character offsets are 0-based UTF-16 code units. On an empty line only character `0` is valid.
- Check `basis: tactic | command` in the response header to confirm how Beam interpreted the position.
- To replace a tactic, probe at its first character after indentation (its before-state).
- Probes are isolated in elaboration state and can run in parallel, but are not an OS sandbox:
  Lean code may perform IO.
- Command positions accept one command; for several, edit the file and sync.
- Pass exact indentation and newlines (CLI: prefer `--stdin`). Beam does not re-indent.
- At a tactic position, do not start with `by` (the probe already runs inside the proof). Multiple
  tactics must start at the same column or be separated with `;`.
- At an unfilled `sorry`, `_`, or `?x` term, `run-at` starts from its goal (text is tactics) and
  `lean_goals` ignores `mode`. A goal-bearing `todo` item selects those goals at its `run_at`
  position (its range start when MCP shows none); on `(run_at none)`, edit the source.
- `run-at` returns no file diagnostics; use `sync` after a real edit for those.
- Tactic probes reject new local `let rec` definitions, even valid ones. Save the enclosing
  declaration and `sync` instead, or probe one complete declaration at a command position.

Prefer small probes at the real source position over scratch files.

## Output Contract

- A successful transport does not mean a successful Lean probe: check `success: true` (CLI:
  `result.success`; MCP: `isError` false and header `success: true`).
- Compact output omissions: `progress:` / `document_progress` is omitted once elaboration is done;
  empty sections and zero diagnostic counts are omitted; `goals` returns Lean-native goal strings;
  empty `hover` returns `v<N>` with `contents: none` (CLI: `{"contents": null, "version": N}`).
- CLI stderr is for humans (progress and streamed diagnostics); never parse it.
- `sync` failures carry structured error fields; save failures with document errors include the
  blocking verdict (`[sync]` on MCP, `error.data.sync` on CLI).
- For setup, transport, or document-state errors, read [troubleshooting](references/troubleshooting.md)
  before retrying or resetting a session. Use returned Lean messages to diagnose `success: false`.

## When To Stop Probing

Before `lake build`, stop affected CLI owners and call `lean_drop_workspace` for affected MCP
workspaces; confirm cleanup, then recreate them afterward.

- The probe result should become real source: edit, save, `sync`.
- Probes stop clarifying the problem: change approach rather than repeating variants.
- On `syncBarrierIncomplete`, follow `[recovery_plan]` (MCP) / `error.data.recovery_plan` (CLI) or
  see [sync barrier recovery](references/troubleshooting.md#sync-barrier-recovery).

For batch evidence, prefer clean CI `lake build` (see [local fallback](references/workflow-details.md#before-a-local-batch-build)).
Checkpoint readiness can include `sorry` warnings and is not proof acceptance; for independent
confirmation, see [trust and validation](references/trust-and-validation.md).

## References

Open only the reference relevant to the task.

- [Workflow details](references/workflow-details.md): positions, profiling, handles, text, diagnostics, progress
- [Run-at examples](references/lean-run-at-semantics.md): common mistakes, including local recursion
- [Commit a probe](references/commit-speculative.md): turning a good probe into a saved edit
- [Handle search](references/mcts-search.md): branching, linear playouts, release patterns
- [Anti-patterns](references/anti-patterns.md): assumptions to avoid
- [Setup and sessions](references/setup-and-recovery.md): installation, sandbox permissions, ownership
