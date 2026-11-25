# Lean Beam MCP Tool Reference

This document specifies the current input/output contracts, annotations, defaults, omission rules,
and limits for all 12 tools exposed by `lean-beam-mcp`. For protocol framing, lifecycle, logging,
and cancellation rules, see [MCP.md](MCP.md) and [SYNC_AND_DIAGNOSTICS.md](SYNC_AND_DIAGNOSTICS.md).

## Tool Summary

| Tool | Annotations | Workspace required | `version` arg | Summary |
| --- | --- | --- | --- | --- |
| [`lean_sync`](#lean_sync) | default | yes | — | Sync on-disk file, wait for diagnostics & readiness, return `version`. |
| [`lean_run_at`](#lean_run_at) | `readOnlyHint` | yes | optional | Speculatively run one Lean command or tactic block at a position. |
| [`lean_goals`](#lean_goals) | `readOnlyHint` | yes | optional | Inspect proof goals before or after a position. |
| [`lean_todo`](#lean_todo) | `readOnlyHint` | yes | optional | Find sorries, holes, incomplete proofs, diagnostics, and resolved code actions. |
| [`lean_search`](#lean_search) | `readOnlyHint` | yes | optional | Search imported and local declarations in a file's elaborated environment. |
| [`lean_hover`](#lean_hover) | `readOnlyHint` | yes | optional | Inspect hover Markdown at a position. |
| [`lean_definition`](#lean_definition) | `readOnlyHint` | yes | optional | Find definition locations for the symbol at a position. |
| [`lean_references`](#lean_references) | `readOnlyHint` | yes | optional | Find reference locations for the symbol at a position (ordered, capped). |
| [`lean_save`](#lean_save) | default | yes | — | Sync and write Lean/Lake build artifacts as a development checkpoint. |
| [`lean_close`](#lean_close) | `idempotentHint` | yes | — | Close a tracked LSP document (including a deleted source). |
| [`lean_drop_workspace`](#lean_drop_workspace) | `idempotentHint` | yes | — | Evict one cached local Lean workspace runtime. |
| [`beam_version`](#beam_version) | `readOnlyHint` | no | — | Return the running MCP server identity and runtime status. |

## Shared Conventions

### Envelope and Errors

- Every `tools/call` response puts compact JSON once in `content[0].text` and omits duplicate
  `structuredContent`.
- Successful calls set `isError: false`. Semantic probe failures (`lean_run_at` with
  `success: false`) still return `isError: false`.
- Tool-level failures set `isError: true` and return:
  ```json
  {"code": "invalidParams", "message": "...", "data": {...}, "document_progress": {...}}
  ```
  (`data` and `document_progress` are omitted when absent).
- All tool input schemas set `additionalProperties: false`; undeclared fields fail with
  `code: "invalidInput"`.

### Common Input Fields

- `workspace` (`object`, required on all `lean_*` tools): `{"root": "/abs/path/to/lean/project"}`.
  Must be an absolute path to an existing Lean/Lake project root (`additionalProperties: false`).
- `path` (`string`): absolute or workspace-relative path to a regular `.lean` file inside
  `workspace.root`.
- `version` (`integer >= 0`, optional on read/probe tools): document version from `lean_sync` or a
  previous query. Omit to automatically sync the current on-disk file and return its `version`; pass
  it during multi-step positional work to fail fast (`contentModified`) if the file changed.
- `line` / `character` (`integer >= 0`): zero-based LSP line and zero-based UTF-16 code-unit
  character offset. On an empty line, only `character: 0` is valid.

### Common Output Omissions and Shapes

- Caller `workspace` is never echoed back on MCP responses.
- `document_progress` (`{"updates": N, "done": false, "range_start_line"?: N, "range_end_line"?: N}`)
  is attached only when elaboration is still incomplete (`done: false`); completed progress is
  omitted.
- Empty arrays (`messages`, `traces`, `blocking_diagnostics`, `blocking_messages`, `items`), zero
  diagnostic counters, `"reason": "ok"` when `save_ready: true`, `"truncated": false`,
  `"completion_blocking": false`, and `"save_blocking": false` are omitted.
- LSP `Range` objects have the shape
  `{"start": {"line": L, "character": C}, "end": {"line": L, "character": C}}`.
- File paths inside `workspace.root` (in `definition`, `references`, and `todo` cross-file edits /
  `resource_ops`) are normalized relative to `workspace.root`; external paths (e.g., stdlib/elan)
  stay absolute.
- Proof goals (`proof_state.goals` in `lean_run_at`/`lean_todo`, and `goals` in `lean_goals`) are
  rendered as Lean-native strings:
  `"case <name>\nh : <type>\n⊢ <target>"`, with multiline hypothesis types indented by 2 spaces on
  continuation lines.

---

## Tools

### `lean_sync`

Read the current on-disk Lean source into the broker's LSP mirror, wait for diagnostics and
readiness, and return its document version. Never applies speculative text.

- **Annotations:** default (potentially state-changing, not idempotent)

#### Input

| Field | Type | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `workspace` | `object` | yes | — | `{"root": "<abs path>"}` |
| `path` | `string` | yes | — | Path to a `.lean` file inside `workspace.root`. |
| `diagnostics` | `"errors" \| "all"` | no | `"errors"` | `"errors"` reports blocking errors in `readiness.blocking_diagnostics` only; `"all"` also returns non-blocking warnings/info/hints in `diagnostics.items` (deduplicated against `blocking_diagnostics`) and widens live `lean.diagnostic` logs. |
| `refresh` | `boolean` | no | `false` | When `true`, reopen the tracked document from disk so reloaded upstream checkpoints take effect. |

#### Output

| Field | Type | Present when | Description |
| --- | --- | --- | --- |
| `path` | `string` | always | Document path. |
| `version` | `integer` | always | Accepted document version. |
| `readiness` | `object` | always | `{ "save_ready": bool, "reason"?: string, "blocking_error_count"?: int, "blocking_diagnostics"?: [...], "blocking_messages"?: [...] }` (`reason` omitted when `save_ready: true` and `"ok"`). |
| `diagnostics` | `object` | non-zero counts or non-empty `items` | `{ "counts"?: { non-zero severity counts + "total" }, "items"?: [...] }`. |

Each `blocking_diagnostics` entry has `{ "range", "severity", "message", "save_blocking"?: true, "completion_blocking"?: true }`.
Each `blocking_messages` entry has `{ "message", "save_blocking"?: true, "completion_blocking"?: true }`.
Each `diagnostics.items` entry has `{ "path", "severity", "range", "message", "completion_blocking"?: true, "save_blocking"?: true }`.

#### Example Output (clean file)

```json
{"path":"Beam/Version.lean","version":1,"readiness":{"save_ready":true}}
```

---

### `lean_run_at`

Speculatively run one Lean command or tactic block at a file position. The text is not persisted as
source and no follow-up state is kept. To keep a result, edit and save the Lean file yourself, then
call `lean_sync`.

- **Annotations:** `readOnlyHint: true` (advisory; probes are not an OS sandbox and Lean code may perform IO)
- **Limits:**
  - Command positions accept one command per call (not a sequence of top-level commands).
  - Tactic probes reject new local `let rec` definitions, even valid ones; save the enclosing
    declaration and call `lean_sync` instead.
  - `#guard_msgs` is unsupported with `profile: true`.

#### Input

| Field | Type | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `workspace` | `object` | yes | — | `{"root": "<abs path>"}` |
| `path` | `string` | yes | — | Path to a `.lean` file. |
| `version` | `integer >= 0` | no | auto-sync | Document version. |
| `line` | `integer >= 0` | yes | — | Zero-based LSP line. |
| `character` | `integer >= 0` | yes | — | Zero-based UTF-16 character. |
| `text` | `string` | yes | — | One Lean command or tactic block (no leading `by` inside a tactic block; Beam does not re-indent). |
| `profile` | `boolean` | no | `false` | Return inclusive elaboration timing breakdown (`elapsed_ms`, `summary`, `spans`). |

#### Output

| Field | Type | Present when | Description |
| --- | --- | --- | --- |
| `version` | `integer` | always | Document version probed against. |
| `success` | `boolean` | always | `true` if elaboration succeeded without semantic errors. |
| `messages` | `array` | non-empty | `[{ "severity": string, "text": string }]` |
| `traces` | `array` | non-empty | `string[]` |
| `proof_state` | `object` | tactic/hole context | `{ "goals": string[] }` (empty array `[]` means goals were closed). |
| `profile` | `object` | `profile: true` and elaboration reached | `{ "elapsed_ms", "initial_threshold_ms", "summary": { "top_spans", "phase_spans", "collapsed_spans", "omitted_from_top" }, "spans": [...], "truncated": bool }`. |

#### Example Output

```json
{"version":1,"success":true,"proof_state":{"goals":[]}}
```

---

### `lean_goals`

Inspect Lean goals before or after a file position.

- **Annotations:** `readOnlyHint: true`
- **Limits:** `mode` is ignored on term placeholders (`sorry`, `_`, `?x`).

#### Input

| Field | Type | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `workspace` | `object` | yes | — | `{"root": "<abs path>"}` |
| `path` | `string` | yes | — | Path to a `.lean` file. |
| `version` | `integer >= 0` | no | auto-sync | Document version. |
| `line` | `integer >= 0` | yes | — | Zero-based LSP line. |
| `character` | `integer >= 0` | yes | — | Zero-based UTF-16 character. |
| `mode` | `"before" \| "after"` | no | `"before"` | Inspect goals before or after the position. |

#### Output

| Field | Type | Present when | Description |
| --- | --- | --- | --- |
| `version` | `integer` | always | Document version. |
| `goals` | `string[]` | always | Lean-native goal strings (`[]` if no open goals at that position). |

#### Example Output

```json
{"version":1,"goals":["⊢ True"]}
```

---

### `lean_todo`

Inspect agent-actionable Lean todo items (`sorry`, holes, incomplete proofs, diagnostics, and
resolved code actions) in a file or optional range.

- **Annotations:** `readOnlyHint: true`
- **Limits:**
  - Code actions require a range and run only on the single command at the range end; an empty
    code-action result does not establish completeness.
  - At most 5 lazy code actions are resolved in-band per call; unresolved actions beyond the cap or
    whose resolution fails are returned with `"resolved": false`.
  - `run_at_position` for `incomplete_proof` is at the command end; some goal-bearing items have no
    selectable `run_at_position`.

#### Input

| Field | Type | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `workspace` | `object` | yes | — | `{"root": "<abs path>"}` |
| `path` | `string` | yes | — | Path to a `.lean` file. |
| `version` | `integer >= 0` | no | auto-sync | Document version. |
| `start_line` | `integer >= 0` | no | whole file | Pass `start_line` + `end_line` for whole lines, all 4 range fields for character precision, or none for the whole file (without code actions). |
| `start_character` | `integer >= 0` | no | — | Zero-based UTF-16 start character (requires all 4 range fields). |
| `end_line` | `integer >= 0` | no | — | Zero-based LSP end line. |
| `end_character` | `integer >= 0` | no | — | Zero-based UTF-16 end character (requires all 4 range fields). |
| `kinds` | `string[]` | no | all | Subset of `["sorry", "hole", "diagnostic", "code_action", "incomplete_proof"]`; omit or `[]` for all kinds. |

#### Output

| Field | Type | Present when | Description |
| --- | --- | --- | --- |
| `version` | `integer` | always | Document version. |
| `range` | `Range` | always | Effective LSP range inspected. |
| `items` | `array` | always | Array of todo item objects (see below). |

Each item in `items` has:
- `kind`: `"sorry" | "hole" | "diagnostic" | "code_action" | "incomplete_proof"`
- `range`: `Range`
- `run_at_position` (optional): `{"line": L, "character": C}`
- `message` (optional): `string`
- `severity` (optional): `"error" | "warning" | "information" | "hint" | "unknown"`
- `proof_state` (optional): `{"goals": string[]}`
- `code_action` (optional):
  - `title`: `string`
  - `resolved`: `false` (present only when lazy resolution was skipped or failed)
  - `edits` (omitted when empty): `[{"path"?: string, "range": Range, "new_text": string}]` (`path` is included only when targeting a file other than the queried document)
  - `resource_ops` (omitted when empty): `[{"kind": "create"|"delete", "path": string, "options"?: ...}]` or `[{"kind": "rename", "old_path": string, "new_path": string, "options"?: ...}]`

#### Example Output

```json
{"version":1,"range":{"start":{"line":42,"character":0},"end":{"line":42,"character":33}},"items":[{"kind":"code_action","range":{"start":{"line":42,"character":32},"end":{"line":42,"character":33}},"run_at_position":{"line":42,"character":32},"message":"Replace fixture hole lazily with 42","code_action":{"title":"Replace fixture hole lazily with 42","edits":[{"range":{"start":{"line":42,"character":32},"end":{"line":42,"character":33}},"new_text":"42"}]}},{"kind":"hole","range":{"start":{"line":42,"character":32},"end":{"line":42,"character":33}},"run_at_position":{"line":42,"character":32},"message":"term hole","proof_state":{"goals":["⊢ Nat"]}}]}
```

---

### `lean_search`

Search imported and local Lean declarations in a file's elaborated environment by name, module
prefix, or kind. Waits for the file to finish elaborating.

- **Annotations:** `readOnlyHint: true`
- **Limits:** At least one of `query` (non-empty) or `module_prefix` (non-empty) must be provided.

#### Input

| Field | Type | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `workspace` | `object` | yes | — | `{"root": "<abs path>"}` |
| `path` | `string` | yes | — | Path to a `.lean` file whose elaborated environment to search. |
| `version` | `integer >= 0` | no | auto-sync | Document version. |
| `query` | `string` | conditional | `""` | Whitespace-separated substrings matched case-insensitively against full declaration names. Required unless `module_prefix` is provided. |
| `module_prefix` | `string` | conditional | none | Module name prefix filter (e.g., `"Init.Data.Nat"`). |
| `kind` | `string` | no | any | One of `"theorem"`, `"def"`, `"inductive"`, `"structure"`, `"class"`, `"abbrev"`, `"opaque"`, `"axiom"`, `"other"`. |
| `limit` | `integer` | no | `20` | Maximum hits to return (`1..50`). |

#### Output

| Field | Type | Present when | Description |
| --- | --- | --- | --- |
| `version` | `integer` | always | Document version. |
| `hits` | `array` | always | `[{ "name": string, "kind": string, "type": string, "module"?: string, "doc"?: string }]` |
| `total_matches` | `integer` | always | Total matching declarations before `limit`. |
| `truncated` | `boolean` | only when `true` | Present and `true` when `total_matches > hits.length`. |

#### Example Output

```json
{"version":1,"hits":[{"kind":"theorem","module":"Init.Data.Nat.Basic","name":"Nat.add_comm","type":"∀ (n m : Nat), n + m = m + n"}],"total_matches":1}
```

---

### `lean_hover`

Inspect Lean hover information at a file position.

- **Annotations:** `readOnlyHint: true`

#### Input

| Field | Type | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `workspace` | `object` | yes | — | `{"root": "<abs path>"}` |
| `path` | `string` | yes | — | Path to a `.lean` file. |
| `version` | `integer >= 0` | no | auto-sync | Document version. |
| `line` | `integer >= 0` | yes | — | Zero-based LSP line. |
| `character` | `integer >= 0` | yes | — | Zero-based UTF-16 character. |

#### Output

| Field | Type | Present when | Description |
| --- | --- | --- | --- |
| `version` | `integer` | always | Document version. |
| `contents` | `string \| null` | always | Flattened Markdown hover string, or `null` when Lean has no hover info at that position. |
| `range` | `Range` | when provided by Lean | Highlighted token range. |

#### Example Output

```json
{"version":1,"contents":"```lean\nTrue : Prop\n```\n...","range":{"start":{"line":0,"character":10},"end":{"line":0,"character":14}}}
```

Empty hover:
```json
{"version":1,"contents":null}
```

---

### `lean_definition`

Find Lean definitions for the symbol at a file position.

- **Annotations:** `readOnlyHint: true`

#### Input

| Field | Type | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `workspace` | `object` | yes | — | `{"root": "<abs path>"}` |
| `path` | `string` | yes | — | Path to a `.lean` file. |
| `version` | `integer >= 0` | no | auto-sync | Document version. |
| `line` | `integer >= 0` | yes | — | Zero-based LSP line. |
| `character` | `integer >= 0` | yes | — | Zero-based UTF-16 character. |

#### Output

| Field | Type | Present when | Description |
| --- | --- | --- | --- |
| `version` | `integer` | always | Document version. |
| `locations` | `array` | always | `[{ "path": string, "range": Range }]` (`[]` if none found). |

#### Example Output

```json
{"version":1,"locations":[{"path":"/home/user/.local/share/elan/toolchains/leanprover--lean4---v4.34.1/src/lean/Init/Prelude.lean","range":{"start":{"line":268,"character":10},"end":{"line":268,"character":14}}}]}
```

---

### `lean_references`

Find Lean references for the symbol at a file position. Waits for the file's reference index
(`waitForILeans`) to finish elaborating.

- **Annotations:** `readOnlyHint: true`
- **Ordering:** Locations in the requested document appear first, followed by other files sorted by
  URI and range, before applying `limit`.

#### Input

| Field | Type | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `workspace` | `object` | yes | — | `{"root": "<abs path>"}` |
| `path` | `string` | yes | — | Path to a `.lean` file. |
| `version` | `integer >= 0` | no | auto-sync | Document version. |
| `line` | `integer >= 0` | yes | — | Zero-based LSP line. |
| `character` | `integer >= 0` | yes | — | Zero-based UTF-16 character. |
| `include_declaration` | `boolean` | no | `true` | Include the symbol's declaration location. |
| `limit` | `integer` | no | `50` | Maximum locations to return (`1..200`). |

#### Output

| Field | Type | Present when | Description |
| --- | --- | --- | --- |
| `version` | `integer` | always | Document version. |
| `locations` | `array` | always | `[{ "path": string, "range": Range }]` |
| `total` | `integer` | only when truncated | Total reference count before applying `limit`. |
| `truncated` | `boolean` | only when truncated | Present and `true` when `total > locations.length`. |

#### Example Output

```json
{"version":1,"truncated":true,"total":387,"locations":[{"path":"GoalSmoke.lean","range":{"start":{"line":0,"character":10},"end":{"line":0,"character":14}}}]}
```

---

### `lean_save`

Read and synchronize the current on-disk Lean source, then write Lean/Lake build artifacts
(`.olean`, `.ilean`, `.c`, `.trace`, plus optional server/private/ir/bc artifacts) as a zero-build
development checkpoint when possible.

- **Annotations:** default (writes build artifacts, not idempotent)
- **Limits:**
  - Checkpoints only the target module; does not validate importers.
  - Fails with `saveUnsupportedSetup` on batch-only `moreLeanArgs`, or `saveImportsChanged` if an
    imported module changed on disk (recover by saving stale deps and calling
    `lean_sync { refresh: true }`).

#### Input

| Field | Type | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `workspace` | `object` | yes | — | `{"root": "<abs path>"}` |
| `path` | `string` | yes | — | Path to a `.lean` file. |
| `diagnostic_scope` | `"errors" \| "all"` | no | `"errors"` | Severity filter for live `lean.diagnostic` logs during save. |

#### Output

| Field | Type | Present when | Description |
| --- | --- | --- | --- |
| `path` | `string` | always | Source path. |
| `module` | `string` | always | Lean module name. |
| `version` | `integer` | always | Saved document version. |
| `source_hash` | `string` | always | Normalized source hash written to the trace. |
| `olean`, `ilean`, `c`, `trace` | `string` | always | Written artifact paths. |
| `olean_server`, `olean_private`, `ir`, `ir_sig`, `bc` | `string` | when produced | Optional backend artifact paths. |
| `sync` | `object` | always | Same shape as [`lean_sync`](#lean_sync) output. |

---

### `lean_close`

Close the tracked LSP document, including a deleted source.

- **Annotations:** `idempotentHint: true`

#### Input

| Field | Type | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `workspace` | `object` | yes | — | `{"root": "<abs path>"}` |
| `path` | `string` | yes | — | Document path to close (may refer to a deleted file). |

#### Output

| Field | Type | Present when | Description |
| --- | --- | --- | --- |
| `closed` | `boolean` | always | `true` if a tracked document was removed; `false` if already closed or unknown. |

#### Example Output

```json
{"closed":true}
```

---

### `lean_drop_workspace`

Evict one local Lean workspace cache. A later request recreates it lazily.

- **Annotations:** `idempotentHint: true`

#### Input

| Field | Type | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `workspace` | `object` | yes | — | `{"root": "<abs path>"}` |

#### Output

| Field | Type | Present when | Description |
| --- | --- | --- | --- |
| `dropped` | `boolean` | always | `true` if a cached workspace was evicted; `false` if none was cached. |
| `reason` | `string` | when `dropped: false` | `"notFound"` when the workspace was not cached. |

#### Example Output

```json
{"dropped":true}
```

---

### `beam_version`

Return the running Lean Beam MCP server identity for bug reports and refresh checks. Does not start
a broker runtime.

- **Annotations:** `readOnlyHint: true`

#### Input

Empty object `{}` (`additionalProperties: false`; takes no `workspace`).

#### Output

| Field | Type | Present when | Description |
| --- | --- | --- | --- |
| `name` | `string` | always | `"lean-beam-mcp"` |
| `version` | `string` | always | Beam version (e.g. `"0.2.0"`). |
| `mcp_protocol` | `string` | always | Server's preferred MCP protocol revision (e.g. `"2026-07-28"`). |
| `runtime_active` | `boolean` | always | Whether a broker runtime has been started in this process. |
| `wrapper`, `beam_home`, `beam_cli`, `server_binary`, `runtime_payload`, `manifest`, `source_commit`, `bundled_lean`, `source_branch`, `source_dirty`, `runtime_current`, `runtime_error` | `string` / `boolean` | when known | Installation/build identity metadata. |
