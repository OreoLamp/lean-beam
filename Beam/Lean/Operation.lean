/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Broker.Protocol
import Beam.JsonSchema
import Beam.LSP.Search
import Beam.LSP.Todo
import Beam.LSP.Lib.Position

open Lean

namespace Beam.Lean

/--
Curated Lean operations exposed on Beam's MCP surface above the raw LSP layer.

These operations and their `*Input` types own MCP argument names, defaults, and validation. The CLI
does not reuse them: `Beam.Cli.LeanOperation` constructs typed broker requests directly.
-/
inductive Operation where
  | runAt
  | hover
  | definition
  | references
  | goals
  | todo
  | search
  | sync
  | save
  | close
  deriving BEq, Repr

def Operation.all : Array Operation := #[
  .runAt,
  .hover,
  .definition,
  .references,
  .goals,
  .todo,
  .search,
  .sync,
  .save,
  .close
]

def Operation.key : Operation → String
  | .runAt => "run_at"
  | .hover => "hover"
  | .definition => "definition"
  | .references => "references"
  | .goals => "goals"
  | .todo => "todo"
  | .search => "search"
  | .sync => "sync"
  | .save => "save"
  | .close => "close"

instance : ToJson Operation where
  toJson op := toJson op.key

private def operationDescription (syncOperation : String) : Operation → String
  | .runAt => s!"Speculatively run one Lean command or tactic block at a file position (at a tactic or sorry/_/hole position, pass bare tactics without 'by'; at a command position, pass one command). The text is not persisted as source; to keep a result, first edit and save the Lean file yourself, then call {syncOperation}."
  | .hover => "Inspect Lean hover information at a file position."
  | .definition => "Find Lean definitions for the symbol at a file position."
  | .references => "Find Lean references for the symbol at a file position."
  | .goals => "Inspect Lean goals before or after a file position. Defaults to before; mode is ignored on term placeholders (sorry, _, ?x)."
  | .todo => "Inspect agent-actionable Lean todo items (sorry, holes, incomplete proofs, diagnostics, and resolved code actions) in a file or optional range. Code actions use the command at the range end; empty code actions do not establish completeness, and the run_at position is at the command end."
  | .search => "Search imported and local Lean declarations in a file's elaborated environment by name, module prefix, or kind. Waits for the file to finish elaborating."
  | .sync => "Read the current on-disk Lean source into the broker's LSP mirror, wait for diagnostics and readiness, and return its document version. Set refresh=true to reload upstream checkpoints, and diagnostics='all' to include warnings/info. Never applies speculative text."
  | .save => "Read and synchronize the current on-disk Lean source, then write Lean/Lake build artifacts as a zero-build development checkpoint when possible."
  | .close => "Close the tracked LSP document, including a deleted source."

/-- Transport-wide rule; MCP states it once in its server instructions. -/
def sourceFileInvariant : String :=
  "Beam never applies source edits to `.lean` files on disk; the client applies source edits."

private def executesSuppliedLeanText : Operation → Bool
  | .runAt => true
  | _ => false

private def speculativeCaveat : String :=
  "Tactic probes reject new local `let rec` definitions, even valid ones; save the enclosing declaration and sync instead. Probes are not an OS sandbox: Lean code may perform IO."

/-- Describe an operation, naming the transport's sync operation in the keep-a-result guidance. -/
def Operation.description (operation : Operation) (syncOperation : String := "the sync operation") :
    String :=
  String.intercalate " " <|
    [operationDescription syncOperation operation] ++
      (if executesSuppliedLeanText operation then [speculativeCaveat] else [])

def referencesDefaultLimit : Nat := 50
def referencesMaxLimit : Nat := 200

private def pathField : String × Json :=
  ("path", Beam.JsonSchema.string
    "Absolute or relative path to a regular .lean source inside the workspace root.")

private def versionField : String × Json :=
  ("version", Beam.JsonSchema.natural "Optional document version from sync; omit to use the current on-disk file and return version.")

private def positiveIntSchema (description : String) : Json :=
  Json.mkObj [
    ("type", toJson "integer"),
    ("minimum", toJson (1 : Nat)),
    ("description", toJson description)
  ]

private def lineField : String × Json :=
  ("line", positiveIntSchema "One-based line number (minimum 1).")

private def characterField : String × Json :=
  ("character", Beam.JsonSchema.natural "Zero-based UTF-16 character column.")

private def rangeStartLineField : String × Json :=
  ("start_line", positiveIntSchema "One-based start line (minimum 1). Pass start_line and end_line for whole lines, all four range fields for character precision, or none for the whole file without code actions.")

private def rangeStartCharacterField : String × Json :=
  ("start_character", Beam.JsonSchema.natural "Zero-based UTF-16 start character column.")

private def rangeEndLineField : String × Json :=
  ("end_line", positiveIntSchema "One-based end line (minimum 1).")

private def rangeEndCharacterField : String × Json :=
  ("end_character", Beam.JsonSchema.natural "Zero-based UTF-16 end character column.")

private def runAtTextField : String × Json :=
  ("text", Beam.JsonSchema.string "One Lean command or tactic block to run at the selected position. Top-level command sequences are not accepted by one runAt call.")

private def profileField : String × Json :=
  ("profile", Beam.JsonSchema.bool
    "Set true to compare proof candidates with `elapsed_ms` and labeled inclusive costs in `[top_spans]` / `[phase_spans]`; raw `[spans]` remain available. For kernel and sharing costs, use `lean_run_at` on a complete declaration at its first doc comment, attribute, or keyword. `#guard_msgs` unsupported. Lean failures may include profiles; parse failures do not. Spans may overlap or be partial. Profiling and label rendering add overhead.")

private def kindsField : String × Json :=
  ("kinds", Beam.JsonSchema.enumStringArray "Todo kinds to include. Omit or pass [] for all kinds."
    Beam.LSP.Todo.TodoKind.allKeys)

private def includeDeclarationField : String × Json :=
  ("include_declaration", Beam.JsonSchema.bool
    "When true, include the declaration location in reference results. Defaults to true.")

private def referencesLimitField : String × Json :=
  ("limit", Json.mkObj [
    ("type", toJson "integer"),
    ("minimum", toJson (1 : Nat)),
    ("maximum", toJson referencesMaxLimit),
    ("description", toJson s!"Maximum locations to return (1..{referencesMaxLimit}, default {referencesDefaultLimit}).")
  ])

private def goalsModeField : String × Json :=
  ("mode", Beam.JsonSchema.enumString "Whether to inspect goals before or after the file position. Defaults to before."
    #["before", "after"])

private def saveDiagnosticScopeField : String × Json :=
  ("diagnostic_scope", Beam.JsonSchema.enumString
    "Select user-facing diagnostic severities for live logging. Defaults to errors. This setting does not control Lake setup status or silent editor-only messages."
    #["errors", "all"])

private def syncDiagnosticsField : String × Json :=
  ("diagnostics", Beam.JsonSchema.enumString
    "Diagnostic scope to return. Defaults to errors (reported in `[blocking]`); set 'all' to also include non-blocking warnings/info in `[diagnostics]`."
    #["errors", "all"])

private def refreshField : String × Json :=
  ("refresh", Beam.JsonSchema.bool
    "When true, reopen the tracked document from disk so reloaded upstream checkpoints take effect.")

private def compactField : String × Json :=
  ("compact", Beam.JsonSchema.bool
    "When true, show only the first line of each diagnostic message plus an omitted-line count.")

private def searchQueryField : String × Json :=
  ("query", Beam.JsonSchema.string
    "Whitespace-separated substrings matched case-insensitively against full declaration names.")

private def searchModulePrefixField : String × Json :=
  ("module_prefix", Beam.JsonSchema.string
    "Optional module name prefix filter (for example Init.Data.Nat).")

private def searchKindField : String × Json :=
  ("kind", Beam.JsonSchema.enumString
    "Optional declaration kind filter."
    #["theorem", "def", "inductive", "structure", "class", "abbrev", "opaque", "axiom", "other"])

private def searchLimitField : String × Json :=
  ("limit", Json.mkObj [
    ("type", toJson "integer"),
    ("minimum", toJson (1 : Nat)),
    ("maximum", toJson Beam.LSP.Search.maxLimit),
    ("description", toJson s!"Maximum hits to return (1..{Beam.LSP.Search.maxLimit}, default 20).")
  ])

private def positionFields : List (String × Json) :=
  [pathField, versionField, lineField, characterField]

private def rangeFields : List (String × Json) :=
  [
    pathField,
    versionField,
    rangeStartLineField,
    rangeStartCharacterField,
    rangeEndLineField,
    rangeEndCharacterField
  ]

open Beam.JsonSchema in
def Operation.inputSchema : Operation → Json
  | .runAt =>
      inputObject (positionFields ++ [runAtTextField, profileField]) #["path", "line", "character", "text"]
  | .hover | .definition =>
      inputObject positionFields #["path", "line", "character"]
  | .references =>
      inputObject (positionFields ++ [includeDeclarationField, referencesLimitField]) #["path", "line", "character"]
  | .goals =>
      inputObject (positionFields ++ [goalsModeField]) #["path", "line", "character"]
  | .todo =>
      inputObject (rangeFields ++ [kindsField]) #["path"]
  | .search =>
      inputObject [pathField, versionField, searchQueryField, searchModulePrefixField, searchKindField, searchLimitField]
        #["path"]
  | .sync =>
      inputObject [pathField, syncDiagnosticsField, refreshField, compactField] #["path"]
  | .save =>
      inputObject [pathField, saveDiagnosticScopeField] #["path"]
  | .close =>
      inputObject [("path", string "Document path to close, including a deleted source.")] #["path"]

/-- Reject fields outside the closed schema owned by one Lean operation. -/
def Operation.validateInputFields (operation : Operation) (input : Json) : Except String Unit :=
  Beam.JsonSchema.validateInputFields operation.key operation.inputSchema input

private def inputValue (j : Json) (field expected : String) : Except String Json :=
  match j.getObjVal? field with
  | .ok value => .ok value
  | .error _ => .error s!"{field}: required value is missing ({expected})"

/-- Decode a public argument at its field boundary, without exposing Lean structure names. -/
private def inputField [FromJson α] (j : Json) (field expected : String) : Except String α := do
  let value ← inputValue j field expected
  (fromJson? value).mapError fun _ => s!"{field}: {expected}"

/-- Decode a 1-based line number at the public boundary, rejecting `0`. -/
private def positiveLineField
    (j : Json)
    (field : String)
    (expected : String := "positive integer (1-based line) expected") : Except String Nat := do
  let n ← inputField (α := Nat) j field expected
  if (Beam.LSP.Lib.PublicPosition.lineToLsp? n).isNone then
    throw s!"{field}: {expected}"
  pure n

private def optionalField? [FromJson α] (j : Json) (field : String) : Except String (Option α) := do
  match j.getObjVal? field with
  | .ok value =>
      match fromJson? value with
      | .ok decoded => pure (some decoded)
      | .error err => throw s!"invalid '{field}': {err}"
  | .error _ =>
      pure none

private def optionalInputField? [FromJson α] (j : Json) (field expected : String) :
    Except String (Option α) :=
  match j.getObjVal? field with
  | .ok value =>
      (fromJson? value).mapError fun _ => s!"{field}: {expected}"
  | .error _ =>
      .ok none

private def optionalJsonField [ToJson α] (field : String) : Option α → List (String × Json)
  | some value => [(field, toJson value)]
  | none => []

/-- Input for position-based Lean execution. Coordinates use 1-based lines and 0-based UTF-16 character units. -/
structure RunAtInput where
  path : String
  version? : Option Nat := none
  line : Nat
  character : Nat
  text : String
  profile? : Option Bool := none

instance : ToJson RunAtInput where
  toJson input := Json.mkObj <|
    [("path", toJson input.path)] ++
    optionalJsonField "version" input.version? ++
    [
      ("line", toJson input.line),
      ("character", toJson input.character),
      ("text", toJson input.text)
    ] ++ optionalJsonField "profile" input.profile?

instance : FromJson RunAtInput where
  fromJson? j := do
    pure {
      path := ← inputField j "path" "string expected"
      version? := ← optionalInputField? (α := Nat) j "version" "non-negative integer expected"
      line := ← positiveLineField j "line"
      character := ← inputField j "character" "non-negative integer expected"
      text := ← inputField j "text" "string expected"
      profile? := ← optionalField? (α := Bool) j "profile"
    }

/-- Input for position-based Lean inspection operations. -/
structure PositionInput where
  path : String
  version? : Option Nat := none
  line : Nat
  character : Nat

instance : ToJson PositionInput where
  toJson input := Json.mkObj <|
    [("path", toJson input.path)] ++
    optionalJsonField "version" input.version? ++
    [("line", toJson input.line), ("character", toJson input.character)]

instance : FromJson PositionInput where
  fromJson? j := do
    pure {
      path := ← inputField j "path" "string expected"
      version? := ← optionalInputField? (α := Nat) j "version" "non-negative integer expected"
      line := ← positiveLineField j "line"
      character := ← inputField j "character" "non-negative integer expected"
    }

/-- Input for Lean reference queries. -/
structure ReferencesInput where
  path : String
  version? : Option Nat := none
  line : Nat
  character : Nat
  includeDeclaration? : Option Bool := none
  limit? : Option Nat := none

instance : ToJson ReferencesInput where
  toJson input :=
    Json.mkObj <|
      [("path", toJson input.path)] ++
      optionalJsonField "version" input.version? ++
      [ ("line", toJson input.line)
      , ("character", toJson input.character)
      ] ++
      optionalJsonField "include_declaration" input.includeDeclaration? ++
      optionalJsonField "limit" input.limit?

instance : FromJson ReferencesInput where
  fromJson? j := do
    let path ← inputField (α := String) j "path" "string expected"
    let version? ← optionalInputField? (α := Nat) j "version" "non-negative integer expected"
    let line ← positiveLineField j "line"
    let character ← inputField (α := Nat) j "character" "non-negative integer expected"
    let includeDeclaration? ← optionalField? (α := Bool) j "include_declaration"
    let limit? ← optionalInputField? (α := Nat) j "limit" s!"integer between 1 and {referencesMaxLimit} expected"
    if limit?.any (fun n => n == 0 || n > referencesMaxLimit) then
      throw s!"limit: integer between 1 and {referencesMaxLimit} expected"
    pure { path, version?, line, character, includeDeclaration?, limit? }

inductive GoalsMode where
  | before
  | after
  deriving BEq, Repr

def GoalsMode.key : GoalsMode → String
  | .before => "before"
  | .after => "after"

def GoalsMode.toBrokerMode : GoalsMode → Beam.Broker.GoalMode
  | .before => .before
  | .after => .after

instance : ToJson GoalsMode where
  toJson mode := toJson mode.key

instance : FromJson GoalsMode where
  fromJson?
    | .str "before" => .ok .before
    | .str "after" => .ok .after
    | j => .error s!"expected goals mode 'before' or 'after', got {j.compress}"

/-- Input for read-only Lean goal inspection at a file position. -/
structure GoalsInput where
  path : String
  version? : Option Nat := none
  line : Nat
  character : Nat
  mode? : Option GoalsMode := none

instance : ToJson GoalsInput where
  toJson input := Json.mkObj <|
    [("path", toJson input.path)] ++
    optionalJsonField "version" input.version? ++
    [("line", toJson input.line), ("character", toJson input.character)] ++
    optionalJsonField "mode" input.mode?

instance : FromJson GoalsInput where
  fromJson? j := do
    pure {
      path := ← inputField j "path" "string expected"
      version? := ← optionalInputField? (α := Nat) j "version" "non-negative integer expected"
      line := ← positiveLineField j "line"
      character := ← inputField j "character" "non-negative integer expected"
      mode? := ← optionalInputField? (α := GoalsMode) j "mode" "'before' or 'after' expected"
    }

/-- Input for Lean todo inspection operations. -/
structure TodoInput where
  path : String
  version? : Option Nat := none
  /-- The whole document when omitted. -/
  range? : Option Beam.Broker.TodoRange := none
  kinds? : Option (Array Beam.LSP.Todo.TodoKind) := none

instance : ToJson TodoInput where
  toJson input :=
    Json.mkObj <|
      [("path", toJson input.path)] ++
      optionalJsonField "version" input.version? ++
      (match input.range? with
      | some (.lines startLine endLine) =>
          [ ("start_line", toJson startLine)
          , ("end_line", toJson endLine)
          ]
      | some (.chars range) =>
          [ ("start_line", toJson range.start.line)
          , ("start_character", toJson range.start.character)
          , ("end_line", toJson range.«end».line)
          , ("end_character", toJson range.«end».character)
          ]
      | none => []) ++
      (match input.kinds? with
      | some kinds => [("kinds", toJson kinds)]
      | none => [])

instance : FromJson TodoInput where
  fromJson? j := do
    let path ← inputField (α := String) j "path" "string expected"
    let version? ← optionalInputField? (α := Nat) j "version" "non-negative integer expected"
    let hasField := fun name => (j.getObjVal? name).toOption.isSome
    let hasSL := hasField "start_line"
    let hasSC := hasField "start_character"
    let hasEL := hasField "end_line"
    let hasEC := hasField "end_character"
    let range? ←
      if !hasSL && !hasSC && !hasEL && !hasEC then
        pure none
      else if hasSL && hasEL && !hasSC && !hasEC then
        let startLine ← positiveLineField j "start_line"
        let endLine ← positiveLineField j "end_line"
        if endLine < startLine then
          throw "end_line: must be >= start_line"
        pure <| some (.lines startLine endLine)
      else
        let position (line character : String) : Except String Lean.Lsp.Position := do
          pure {
            line := ← positiveLineField j line "positive integer (1-based line) expected with the other range fields"
            character := ← inputField j character
              "non-negative integer expected with the other range fields"
          }
        pure <| some (.chars {
          start := ← position "start_line" "start_character"
          «end» := ← position "end_line" "end_character"
        })
    let kinds? ← optionalField? (α := Array Beam.LSP.Todo.TodoKind) j "kinds"
    pure { path, version?, range?, kinds? }

/-- Input for Lean declaration search over a file's elaborated environment. -/
structure SearchInput where
  path : String
  version? : Option Nat := none
  query : String := ""
  modulePrefix? : Option String := none
  kind? : Option Beam.LSP.Search.DeclKind := none
  limit? : Option Nat := none

instance : ToJson SearchInput where
  toJson input := Json.mkObj <|
    [("path", toJson input.path)] ++
    optionalJsonField "version" input.version? ++
    (if input.query.isEmpty then [] else [("query", toJson input.query)]) ++
    optionalJsonField "module_prefix" input.modulePrefix? ++
    optionalJsonField "kind" input.kind? ++
    optionalJsonField "limit" input.limit?

instance : FromJson SearchInput where
  fromJson? j := do
    let path ← inputField j "path" "string expected"
    let version? ← optionalInputField? (α := Nat) j "version" "non-negative integer expected"
    let query := ((← optionalField? (α := String) j "query").getD "").trimAscii.toString
    let modulePrefix? :=
      (← optionalField? (α := String) j "module_prefix").map (·.trimAscii.toString) |>.filter (!·.isEmpty)
    if query.isEmpty && modulePrefix?.isNone then
      throw "query: non-empty string expected unless module_prefix is provided"
    let kind? ← optionalField? (α := Beam.LSP.Search.DeclKind) j "kind"
    let limit? ← optionalField? (α := Nat) j "limit"
    if limit?.any (fun n => n == 0 || n > Beam.LSP.Search.maxLimit) then
      throw s!"limit: integer between 1 and {Beam.LSP.Search.maxLimit} expected"
    pure { path, version?, query, modulePrefix?, kind?, limit? }

/-- Input for path-scoped operations without extra flags. -/
structure PathInput where
  path : String
  deriving ToJson

instance : FromJson PathInput where
  fromJson? j := do
    pure {
      path := ← inputField j "path" "string expected"
    }

/-- Input for MCP sync with optional diagnostic scope, refresh, and compact rendering controls. -/
structure SyncInput where
  path : String
  diagnostics? : Option Beam.Broker.DiagnosticScope := none
  refresh? : Option Bool := none
  compact? : Option Bool := none

instance : ToJson SyncInput where
  toJson input :=
    Json.mkObj <|
      [("path", toJson input.path)] ++
      optionalJsonField "diagnostics" input.diagnostics? ++
      optionalJsonField "refresh" input.refresh? ++
      optionalJsonField "compact" input.compact?

instance : FromJson SyncInput where
  fromJson? j := do
    let path ← inputField (α := String) j "path" "string expected"
    let diagnostics? ← optionalInputField? (α := Beam.Broker.DiagnosticScope) j "diagnostics" "'errors' or 'all' expected"
    let refresh? ← optionalField? (α := Bool) j "refresh"
    let compact? ← optionalField? (α := Bool) j "compact"
    pure { path, diagnostics?, refresh?, compact? }

/-- Input for save operations with optional live diagnostic scope. -/
structure SaveInput where
  path : String
  diagnosticScope? : Option Beam.Broker.DiagnosticScope := none

instance : ToJson SaveInput where
  toJson input :=
    Json.mkObj <|
      [("path", toJson input.path)] ++
      optionalJsonField "diagnostic_scope" input.diagnosticScope?

instance : FromJson SaveInput where
  fromJson? j := do
    let path ← inputField (α := String) j "path" "string expected"
    let diagnosticScope? ← optionalField? (α := Beam.Broker.DiagnosticScope) j "diagnostic_scope"
    pure { path, diagnosticScope? }

private def toZeroBasedLine (line : Nat) : Nat :=
  Beam.LSP.Lib.PublicPosition.lineToLsp line

private def toZeroBasedTodoRange : Beam.Broker.TodoRange → Beam.Broker.TodoRange
  | .lines startLine endLine => .lines (toZeroBasedLine startLine) (toZeroBasedLine endLine)
  | .chars range => .chars {
      start := { range.start with line := toZeroBasedLine range.start.line }
      «end» := { range.«end» with line := toZeroBasedLine range.«end».line }
    }

def RunAtInput.toBrokerRequest (input : RunAtInput) : Beam.Broker.Request := {
  payload := .runAt {
    path := input.path
    version? := input.version?
    line := toZeroBasedLine input.line
    character := input.character
    text := input.text
    profile? := input.profile?
  }
}

def PositionInput.toHoverBrokerRequest (input : PositionInput) : Beam.Broker.Request := {
  payload := .hover {
    path := input.path
    version? := input.version?
    line := toZeroBasedLine input.line
    character := input.character
  }
}

def PositionInput.toDefinitionBrokerRequest (input : PositionInput) : Beam.Broker.Request := {
  payload := .definition {
    path := input.path
    version? := input.version?
    line := toZeroBasedLine input.line
    character := input.character
  }
}

def ReferencesInput.toBrokerRequest (input : ReferencesInput) : Beam.Broker.Request := {
  payload := .references {
    path := input.path
    version? := input.version?
    line := toZeroBasedLine input.line
    character := input.character
    includeDeclaration? := input.includeDeclaration?
    limit? := some (input.limit?.getD referencesDefaultLimit)
  }
}

def GoalsInput.toBrokerRequest (input : GoalsInput) : Beam.Broker.Request := {
  payload := .goals {
    path := input.path
    version? := input.version?
    line := toZeroBasedLine input.line
    character := input.character
    mode? := some ((input.mode?.getD .before).toBrokerMode)
  }
}

def TodoInput.toBrokerRequest (input : TodoInput) : Beam.Broker.Request := {
  payload := .todo {
    path := input.path
    version? := input.version?
    range? := input.range?.map toZeroBasedTodoRange
    kinds? := input.kinds?
  }
}

def SearchInput.toBrokerRequest (input : SearchInput) : Beam.Broker.Request := {
  payload := .search {
    path := input.path
    version? := input.version?
    query := input.query
    modulePrefix? := input.modulePrefix?
    kind? := input.kind?
    limit? := input.limit?
  }
}

def PathInput.toCloseBrokerRequest (input : PathInput) : Beam.Broker.Request := {
  payload := .close { path := input.path }
}

def SyncInput.toSyncBrokerRequest (input : SyncInput) : Beam.Broker.Request :=
  let (diagnosticScope?, diagnosticsInResult?) :=
    match input.diagnostics? with
    | some .all => (some .all, some true)
    | some .errors => (some .errors, none)
    | none => (none, none)
  let payload : Beam.Broker.SyncFileRequest := {
    path := input.path
    diagnosticScope?
    diagnosticsInResult?
  }
  { payload := if input.refresh?.getD false then .refreshFile payload else .syncFile payload }

def SaveInput.toSaveBrokerRequest (input : SaveInput) : Beam.Broker.Request := {
  payload := .saveOlean {
    path := input.path
    diagnosticScope? := input.diagnosticScope?
  }
}

/-- Rendering choices carried by an operation's public input. They select how the edge presents
a result and never reach the broker. -/
structure Presentation where
  /-- Show the first line of each diagnostic message plus an omitted-line count. -/
  compactDiagnostics : Bool := false
  deriving Inhabited, BEq, Repr

/-- Decode a public operation input into its broker request and its presentation choices. -/
def Operation.decode
    (op : Operation)
    (input : Json) : Except String (Beam.Broker.Request × Presentation) := do
  op.validateInputFields input
  let request := fun (req : Beam.Broker.Request) => pure (req, ({} : Presentation))
  match op with
  | .runAt => request (← fromJson? (α := RunAtInput) input).toBrokerRequest
  | .hover => request (← fromJson? (α := PositionInput) input).toHoverBrokerRequest
  | .definition => request (← fromJson? (α := PositionInput) input).toDefinitionBrokerRequest
  | .references => request (← fromJson? (α := ReferencesInput) input).toBrokerRequest
  | .goals => request (← fromJson? (α := GoalsInput) input).toBrokerRequest
  | .todo => request (← fromJson? (α := TodoInput) input).toBrokerRequest
  | .search => request (← fromJson? (α := SearchInput) input).toBrokerRequest
  | .sync =>
      let input ← fromJson? (α := SyncInput) input
      pure (input.toSyncBrokerRequest, { compactDiagnostics := input.compact?.getD false })
  | .save => request (← fromJson? (α := SaveInput) input).toSaveBrokerRequest
  | .close => request (← fromJson? (α := PathInput) input).toCloseBrokerRequest

/-- The broker request of a public operation input. -/
def Operation.toBrokerRequest (op : Operation) (input : Json) : Except String Beam.Broker.Request :=
  (·.1) <$> op.decode input

end Beam.Lean
