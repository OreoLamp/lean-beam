# Lean Beam MCP Tool Reference

This document specifies the inputs, annotations, defaults, limits, and per-tool output of all 12
tools exposed by `lean-beam-mcp`. The general plain-text format, omission rules, and path policy
are owned by [MCP.md, Stable Result Shapes](MCP.md#stable-result-shapes); protocol framing,
lifecycle, logging, and cancellation are in [MCP.md](MCP.md) and
[SYNC_AND_DIAGNOSTICS.md](SYNC_AND_DIAGNOSTICS.md). Output examples below are the exact MCP
`content[0].text`; the CLI returns the same projection as JSON, using the field paths in
[SYNC_AND_DIAGNOSTICS.md](SYNC_AND_DIAGNOSTICS.md).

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

- Every `tools/call` response puts compact plain text once in `content[0].text`; there is no
  `structuredContent` and no `outputSchema`. Programs that need fields should use the CLI.
- Successful calls set `isError: false`. Semantic probe failures (`lean_run_at` with
  `success: false`) still return `isError: false`.
- Tool-level failures set `isError: true` and render `error: <code>`, `message: ...`, error-specific
  headers, and sections such as `[sync]` or `[saved]`:
  ```text
  error: contentModified
  message: document version mismatch
  reason: documentVersionMismatch
  expected_version: 1
  accepted_version: 2
  current_version: 2
  path: Main.lean
  ```
- All tool input schemas set `additionalProperties: false`; undeclared fields fail with
  `error: invalidInput`.

### Common Input Fields

- `workspace` (`object`, required on all `lean_*` tools): `{"root": "/abs/path/to/lean/project"}`.
  Must be an absolute path to an existing Lean/Lake project root (`additionalProperties: false`).
- `path` (`string`): absolute or workspace-relative path to a regular `.lean` file inside
  `workspace.root`.
- `version` (`integer >= 0`, optional on read/probe tools): document version from `lean_sync` or a
  previous query. Omit to automatically sync the current on-disk file and return its `version`; pass
  it during multi-step positional work to fail fast (`contentModified`) if the file changed. A
  version names one text for the server's lifetime, including across automatic eviction; see
  [document versions](SYNC_AND_DIAGNOSTICS.md#command-model).
- `line` (`integer >= 1`) / `character` (`integer >= 0`): 1-based line number and 0-based UTF-16
  code-unit character offset. On an empty line, only `character: 0` is valid.

### Common Output Shape

Results start with `v<N>`, the document version, when the tool has one, followed by `key: value`
headers, then optional `[section]` blocks separated by blank lines. Positions are `line:character`
and ranges `L:C-L:C`, with 1-based lines and 0-based UTF-16 characters. Lists state their full count and add
`truncated: true` only when rows were cut. `progress: incomplete (...)` appears only while
elaboration is unfinished. Goals are Lean-native strings. See
[Stable Result Shapes](MCP.md#stable-result-shapes) for the complete rules, including which paths are
made workspace-relative.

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
| `diagnostics` | `"errors" \| "all"` | no | `"errors"` | `"errors"` reports blocking errors in `[blocking]` only; `"all"` also returns non-blocking warnings/info/hints in `[diagnostics]` (without repeating `[blocking]` entries) and widens live `lean.diagnostic` logs. |
| `refresh` | `boolean` | no | `false` | When `true`, reopen the tracked document from disk so reloaded upstream checkpoints take effect. Without it, `lean_sync` still refreshes once by itself when every stale direct import was already saved by Beam, and reports `refreshed: true`. |
| `compact` | `boolean` | no | `false` | Presentation only: show the first line of each diagnostic message plus `(N more lines)`, counting non-blank lines. The result is otherwise unchanged. |

#### Output

Headers: `v<N>`, `refreshed: true` (only when sync reopened the document by itself; it fenced
concurrent requests on the file and restarted its worker), `save_ready`, `reason` (omitted when
ready with the default `ok`), and `counts` (non-zero severities). Sections: `[blocking]` lists save-
or completion-blocking diagnostics and command messages; `[diagnostics]` lists non-blocking
diagnostics when `diagnostics: "all"`, without repeating `[blocking]` entries. Diagnostics inside a
declaration include `in \`<name>\`` after the range: the namespace-qualified name, each member of a
`mutual` block, or `example` / `instance` for anonymous declarations. Names appear only in this
final result, not in live `lean.diagnostic` log notifications, which are sent before the names are
known. On `syncBarrierIncomplete`, `[recovery_plan]` lists the tool calls to make, with their JSON
arguments (add `workspace`); stale-sync `lake setup-file` logs are condensed to their error lines
with an omitted-line count.

#### Example Output

Clean file:

```text
v1
save_ready: true
```

With `diagnostics: "all"`:

```text
v2
save_ready: false
reason: blockingErrors
counts: 1 error, 1 warning

[blocking]
4:2-4:9: error (save_blocking)
  unknown identifier 'foo'

[diagnostics]
1:4-1:5: warning
  unused variable `x`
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
| `line` | `integer >= 1` | yes | — | One-based line number. |
| `character` | `integer >= 0` | yes | — | Zero-based UTF-16 character. |
| `text` | `string` | yes | — | One Lean command or tactic block (no leading `by` inside a tactic block; Beam does not re-indent). |
| `profile` | `boolean` | no | `false` | Return an inclusive elaboration timing breakdown (`[profile]`, `[top_spans]`, `[phase_spans]`, `[spans]`). |

#### Output

Headers: `v<N>`, `success`, `basis` (`tactic` or `command`), and `goals: N` when the probe has a
proof state (`goals: 0` means it closed every goal). Sections, when non-empty: `[messages]`,
`[traces]`, `[goals]`, and with `profile: true` the `[profile]` summary plus `[top_spans]`,
`[phase_spans]`, and `[spans]` tables.

#### Example Output

```text
v1
success: true
basis: tactic
goals: 0
```

A semantic failure:

```text
v1
success: false

[messages]
error:
  unsolved goals
  ⊢ False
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
| `line` | `integer >= 1` | yes | — | One-based line number. |
| `character` | `integer >= 0` | yes | — | Zero-based UTF-16 character. |
| `mode` | `"before" \| "after"` | no | `"before"` | Inspect goals before or after the position. |

#### Output

Headers: `v<N>` and `goals: N`. Section: `[goals]`, numbered, when there are any.

#### Example Output

```text
v1
goals: 1

[goals]
1:
  h : p
  ⊢ p ∧ True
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
    whose resolution fails are marked `(resolved: false)`.
  - The `run_at` position for `incomplete_proof` is at the command end; some goal-bearing items have
    no selectable position and show `(run_at none)`.

#### Input

| Field | Type | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `workspace` | `object` | yes | — | `{"root": "<abs path>"}` |
| `path` | `string` | yes | — | Path to a `.lean` file. |
| `version` | `integer >= 0` | no | auto-sync | Document version. |
| `start_line` | `integer >= 1` | no | whole file | One-based start line. Pass `start_line` + `end_line` for whole lines, all 4 range fields for character precision, or none for the whole file (without code actions). |
| `start_character` | `integer >= 0` | no | — | Zero-based UTF-16 start character (requires all 4 range fields). |
| `end_line` | `integer >= 1` | no | — | One-based end line. |
| `end_character` | `integer >= 0` | no | — | Zero-based UTF-16 end character (requires all 4 range fields). |
| `kinds` | `string[]` | no | all | Subset of `["sorry", "hole", "diagnostic", "code_action", "incomplete_proof"]`; omit or `[]` for all kinds. |

#### Output

Headers: `v<N>` and `items: N`. Items are grouped into `[diagnostics]`, `[holes]`, `[sorries]`,
`[incomplete_proofs]`, and `[code_actions]` sections. Each item starts with its range, then
`(run_at L:C)` when its `run_at` position differs from the range start or `(run_at none)` when no
source position selects its goals; no suffix means the position is the range start. Goal-bearing
items, including errors from a failing tactic, show their goals.

Code actions show their title, `(resolved: false)` when lazy resolution was skipped or failed, then
one line per change:

- `edit L:C-L:C -> "<text>"` replaces a range; the replacement is always JSON-quoted so indentation
  and newlines stay exact. `delete L:C-L:C` removes a range.
- An edit to a file other than the queried one starts with its workspace-relative path:
  `edit Other.lean 1:0-1:0 -> "import Foo\n"`.
- `resource_op: create <path>`, `resource_op: delete <path>`, and
  `resource_op: rename <old> -> <new>` describe file operations, followed by any non-default
  options that change what happens to existing files: `(overwrite)`, `(ignore_if_exists)`,
  `(recursive)`, `(ignore_if_not_exists)`.

#### Example Output

```text
v1
items: 2

[holes]
3:12-3:13:
  ⊢ Nat

[code_actions]
3:12-3:13: Replace hole with 42
  edit 3:12-3:13 -> "42"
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

Headers: `v<N>`, `matches: N` (total before `limit`), and `truncated: true` when fewer hits are
shown. Section: `[hits]`, each `<kind> <name> (<module>):` followed by its type and any doc line.

#### Example Output

```text
v1
matches: 1

[hits]
theorem Nat.add_comm (Init.Data.Nat.Basic):
  ∀ (n m : Nat), n + m = m + n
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
| `line` | `integer >= 1` | yes | — | One-based line number. |
| `character` | `integer >= 0` | yes | — | Zero-based UTF-16 character. |

#### Output

Headers: `v<N>` and `range` when Lean supplies one, then the hover Markdown after a blank line.
With no hover information, the result is `v<N>` and `contents: none`.

#### Example Output

````text
v1
range: 0:10-0:14

```lean
True : Prop
```
````

Empty hover:

```text
v1
contents: none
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
| `line` | `integer >= 1` | yes | — | One-based line number. |
| `character` | `integer >= 0` | yes | — | Zero-based UTF-16 character. |

#### Output

Headers: `v<N>` and `locations: N`. Section: `[locations]`, a `path`/`range` TSV table.

#### Example Output

```text
v1
locations: 1

[locations]
path	range
Demo/Basic.lean	12:4-12:9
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
| `line` | `integer >= 1` | yes | — | One-based line number. |
| `character` | `integer >= 0` | yes | — | Zero-based UTF-16 character. |
| `include_declaration` | `boolean` | no | `true` | Include the symbol's declaration location. |
| `limit` | `integer` | no | `50` | Maximum locations to return (`1..200`). |

#### Output

Headers: `v<N>`, `locations: N` (total before `limit`), and `truncated: true` when fewer are shown.
Section: `[locations]`, a `path`/`range` TSV table in the order described above.

#### Example Output

```text
v1
locations: 387
truncated: true

[locations]
path	range
Main.lean	0:10-0:14
Other.lean	7:2-7:6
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

Headers: the saved `v<N>`, `module`, `source_hash` (written to the trace), the workspace-relative
`trace` path, and the embedded readiness headers of [`lean_sync`](#lean_sync), plus its `[blocking]`
and `[diagnostics]` sections. The other artifact paths are available from the CLI.

#### Example Output

```text
v3
module: Main
source_hash: 8c1f0e2a
trace: .lake/build/lib/lean/Main.trace
save_ready: true
```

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

`closed: true` if a tracked document was removed; `closed: false` if it was already closed or
unknown.

#### Example Output

```text
closed: true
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

`dropped: true` if a cached workspace was evicted; otherwise `dropped: false` with
`reason: notFound`.

#### Example Output

```text
dropped: true
```

---

### `beam_version`

Return the running Lean Beam MCP server identity for bug reports and refresh checks. Does not start
a broker runtime.

- **Annotations:** `readOnlyHint: true`

#### Input

Empty object `{}` (`additionalProperties: false`; takes no `workspace`).

#### Output

One `key: value` line per known identity field: always `name` and `version`; then, when known,
`mcp_protocol`, `wrapper`, `beam_home`, `beam_cli`, `server_binary`, `runtime_payload`, `manifest`,
`source_commit`, `bundled_lean`, `source_branch`, `source_dirty`, `active_root`, `runtime_active`,
`runtime_current`, and `runtime_error`.

#### Example Output

```text
name: lean-beam-mcp
version: 0.2.0
mcp_protocol: 2026-07-28
runtime_active: false
```

