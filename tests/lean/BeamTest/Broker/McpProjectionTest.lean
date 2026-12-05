/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Mcp.Projection
import Beam.Mcp.Protocol
import BeamTest.Broker.JsonAssert

open Lean
open BeamTest.Broker.JsonAssert

/-! MCP discovery and request adaptation, with the legacy todo scanner cases pending their LSP move. -/

namespace BeamTest.Broker.McpProjectionTest

private def expectRequestPayload
    (label : String)
    (request : Beam.Broker.Request)
    (project : Beam.Broker.RequestPayload → Option α) : IO α := do
  let some payload := project request.payload
    | throw <| IO.userError s!"{label}: unexpected broker operation {request.op.key}"
  pure payload

private def sampleBrokerHandle : Beam.Broker.Handle := {
  workspaceId := "local:/repo"
  epoch := 3
  session := "session"
  raw := toJson ({ value := "raw-handle" } : Beam.LSP.RunAt.Handle)
}

private def expectedLeanOperationSurface : Array Beam.Lean.Operation := #[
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

private def requireSameOperationSurface
    (label : String)
    (actual expected : Array Beam.Lean.Operation) : IO Unit := do
  require s!"{label}: expected size {expected.size}, got {actual.size}"
    (actual.size == expected.size)
  for op in expected do
    require s!"{label}: missing operation {repr op}" (actual.contains op)
  for op in actual do
    require s!"{label}: unexpected operation {repr op}" (expected.contains op)

private def checkToolNames : IO Unit := do
  let cases : Array (String × Beam.Mcp.ToolName) := #[
    ("beam_version", .beamVersion),
    ("lean_drop_workspace", .leanDropWorkspace),
    ("lean_sync", .leanOperation .sync),
    ("lean_run_at", .leanOperation .runAt),
    ("lean_goals", .leanOperation .goals),
    ("lean_todo", .leanOperation .todo),
    ("lean_search", .leanOperation .search),
    ("lean_hover", .leanOperation .hover),
    ("lean_definition", .leanOperation .definition),
    ("lean_references", .leanOperation .references),
    ("lean_save", .leanOperation .save),
    ("lean_close", .leanOperation .close)
  ]
  for (key, expected) in cases do
    let decoded ← expectOk s!"decode {key}" <|
      fromJson? (α := Beam.Mcp.ToolName) (Json.str key)
    require s!"decode {key}: wrong tool" (decoded == expected)

  for removed in #["beam_stats", "beam_feedback_report", "lean_update", "lean_refresh",
      "lean_close_save", "lean_run_at_handle", "lean_run_with", "lean_run_with_linear",
      "lean_release", "lean_signature_help", "lean_document_symbols", "lean_workspace_symbols",
      "lean_code_action_resolve"] do
    match fromJson? (α := Beam.Mcp.ToolName) (Json.str removed) with
    | .ok tool => throw <| IO.userError s!"removed tool {removed} still decoded as {repr tool}"
    | .error _ => pure ()

  match fromJson? (α := Beam.Mcp.ToolName) (Json.str Beam.LSP.RunAt.method) with
  | .ok tool =>
      throw <| IO.userError s!"raw LSP method decoded as MCP tool: {repr tool}"
  | .error _ =>
      pure ()

  match fromJson? (α := Beam.Mcp.ToolName) (Json.str "lean_request_at") with
  | .ok tool =>
      throw <| IO.userError s!"raw request escape hatch decoded as MCP tool: {repr tool}"
  | .error _ =>
      pure ()

private def checkToolDescriptors : IO Unit := do
  requireSameOperationSurface "curated Lean operation surface"
    Beam.Lean.Operation.all
    expectedLeanOperationSurface
  let mut seenToolKeys : Array String := #[]
  for tool in Beam.Mcp.toolNames do
    require s!"duplicate MCP tool name {tool.key}" (!seenToolKeys.contains tool.key)
    seenToolKeys := seenToolKeys.push tool.key
    let decoded ← expectOk s!"decode generated tool key {tool.key}" <|
      fromJson? (α := Beam.Mcp.ToolName) (Json.str tool.key)
    require s!"generated tool key should decode back to {repr tool}" (decoded == tool)
  require "tool names are beam_version, cache eviction, plus curated Lean MCP operations (12 total)"
    (Beam.Mcp.toolNames.size == 12)
  for op in Beam.Lean.Operation.all do
    let projectedTool : Beam.Mcp.ToolName := .leanOperation op
    require s!"Lean operation {repr op} should derive MCP key from operation key"
      (projectedTool.key == "lean_" ++ op.key)
    require s!"shared Lean operation {repr op} should not contain MCP transport guidance"
      (!op.description.contains "tools/call" && !op.description.contains "progressToken")
    require s!"projected MCP operation {repr op} should leave progress controls to instructions"
      (!projectedTool.descriptor.description.contains "progressToken")
    let matchingTools := Beam.Mcp.ToolName.leanOperationTools.filter (fun tool =>
      tool == .leanOperation op)
    require s!"Lean operation {repr op} should have exactly one MCP tool"
      (matchingTools.size == 1)
  -- Bound discovery text independently of how a client selects or caches tools.
  let descriptionChars := Beam.Mcp.toolDescriptors.foldl (· + ·.description.length) 0
  require s!"MCP tool descriptions total {descriptionChars} characters, over their 3000 budget"
    (descriptionChars ≤ 3000)
  let some versionDesc := Beam.Mcp.toolDescriptors.find? (·.name == .beamVersion)
    | throw <| IO.userError "beam version descriptor is missing"
  let versionSchemaProperties ← requireObjVal "beam version schema" "properties" versionDesc.inputSchema
  require "beam version schema should have no input properties" (versionSchemaProperties == Json.mkObj [])
  let some dropDesc := Beam.Mcp.toolDescriptors.find? (·.name == .leanDropWorkspace)
    | throw <| IO.userError "drop workspace descriptor is missing"
  let dropSchemaProperties ← requireObjVal "drop workspace schema" "properties" dropDesc.inputSchema
  let workspaceSchema ← requireObjVal "drop workspace schema properties" "workspace" dropSchemaProperties
  let workspaceProperties ← requireObjVal "workspace descriptor schema" "properties" workspaceSchema
  discard <| requireObjVal "workspace descriptor schema properties" "root" workspaceProperties
  let augmentedSchema ← expectOk "augment object schema" <|
    Beam.JsonSchema.withRequiredProperty Beam.Mcp.emptyInputSchema "workspace"
      (Beam.JsonSchema.string "Workspace selector.")
  let augmentedRequired ← IO.ofExcept <|
    augmentedSchema.getObjValAs? (Array String) "required"
  require "schema augmentation adds required workspace selector"
    (augmentedRequired == #["workspace"])
  for (label, malformed) in #[
      ("missing properties", Json.mkObj [("required", toJson (#[] : Array String))]),
      ("non-object properties", Json.mkObj [
        ("properties", toJson "bad"),
        ("required", toJson (#[] : Array String))
      ]),
      ("non-array required", Json.mkObj [
        ("properties", Json.mkObj []),
        ("required", toJson "bad")
      ])
    ] do
    match Beam.JsonSchema.withRequiredProperty malformed "workspace"
        (Beam.JsonSchema.string "Workspace selector.") with
    | .ok schema =>
        throw <| IO.userError s!"{label} schema augmented unexpectedly: {schema.compress}"
    | .error _ => pure ()
private def checkBrokerRequestAdapters : IO Unit := do
  let root := "/repo"
  let workspaceId := "local:/repo"
  let inWorkspace (json : Json) : Json :=
    json.setObjVal! "workspace" (toJson ({ root } : Beam.Workspace.Descriptor))

  for tool in Beam.Mcp.toolNames do
    let input := Json.mkObj [("__undeclared", toJson true)]
    match tool.validateInputFields input with
    | .ok _ => throw <| IO.userError s!"{tool.key} accepted an undeclared input field"
    | .error err =>
        require s!"{tool.key} undeclared field error names the closed input boundary"
          (err.contains "undeclared input fields")

  for operation in Beam.Lean.Operation.all do
    let input := Json.mkObj [("__undeclared", toJson true)]
    match operation.toBrokerRequest input with
    | .ok _ => throw <| IO.userError s!"{operation.key} accepted an undeclared operation field"
    | .error err =>
        require s!"{operation.key} undeclared field error names the operation input boundary"
          (err.contains "undeclared input fields")

  let runAtInput : Beam.Mcp.RunAtInput := {
    path := "Demo.lean"
    version? := some 12
    line := 4
    character := 2
    text := "exact h"
  }
  let runAtReq ← expectOk "runAt tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .runAt workspaceId (inWorkspace <| toJson runAtInput)
  let runAt ← expectRequestPayload "runAt tool request" runAtReq fun
    | .runAt request => some request
    | _ => none
  require "runAt op" (runAtReq.op == .runAt)
  require "runAt path" (runAt.path == "Demo.lean")
  require "runAt version" (runAt.version? == some 12)
  require "runAt line converts 1-based to 0-based" (runAt.line == 3)
  require "runAt character" (runAt.character == 2)
  require "runAt text" (runAt.text == "exact h")
  require "runAt does not store by default" runAt.storeHandle?.isNone
  requireFieldAbsent "runAt input json" "root" (toJson runAtInput)
  requireFieldAbsent "runAt input json" "workspace" (toJson runAtInput)

  let runAtWorkspaceJson := inWorkspace <| toJson runAtInput
  let runAtWorkspaceReq ← expectOk "runAt workspace tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .runAt workspaceId runAtWorkspaceJson
  require "runAt workspace id is the private canonical cache key"
    (runAtWorkspaceReq.workspaceId? == some workspaceId)

  let positionInput : Beam.Mcp.PositionInput := {
    path := "Demo.lean"
    version? := some 13
    line := 7
    character := 3
  }
  let hoverReq ← expectOk "hover tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .hover workspaceId (inWorkspace <| toJson positionInput)
  let hover ← expectRequestPayload "hover tool request" hoverReq fun
    | .hover request => some request
    | _ => none
  require "hover op" (hoverReq.op == .hover)
  require "hover version" (hover.version? == some 13)

  let definitionReq ← expectOk "definition tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .definition workspaceId
      (inWorkspace <| toJson positionInput)
  let definition ← expectRequestPayload "definition tool request" definitionReq fun
    | .definition request => some request
    | _ => none
  require "definition op" (definitionReq.op == .definition)
  require "definition version" (definition.version? == some 13)

  let referencesInput : Beam.Mcp.ReferencesInput := {
    path := "Demo.lean"
    version? := some 13
    line := 7
    character := 3
    includeDeclaration? := some false
  }
  let referencesReq ← expectOk "references tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .references workspaceId
      (inWorkspace <| toJson referencesInput)
  let references ← expectRequestPayload "references tool request" referencesReq fun
    | .references request => some request
    | _ => none
  require "references op" (referencesReq.op == .references)
  require "references version" (references.version? == some 13)
  require "references include declaration" (references.includeDeclaration? == some false)
  require "references defaults limit to 50" (references.limit? == some 50)
  let referencesJson := toJson referencesInput
  requireJsonBool "references input json" "include_declaration" false referencesJson
  requireFieldAbsent "references input json" "includeDeclaration" referencesJson
  let decodedReferences ← expectOk "decode references input" <|
    fromJson? (α := Beam.Mcp.ReferencesInput) referencesJson
  require "decoded references include declaration" (decodedReferences.includeDeclaration? == some false)

  let goalsBeforeInput : Beam.Mcp.GoalsInput := {
    path := "Demo.lean"
    version? := some 13
    line := 7
    character := 3
    mode? := some .before
  }
  let goalsBeforeReq ← expectOk "goals before tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .goals workspaceId
      (inWorkspace <| toJson goalsBeforeInput)
  let goalsBefore ← expectRequestPayload "goals before tool request" goalsBeforeReq fun
    | .goals request => some request
    | _ => none
  require "goals before op" (goalsBeforeReq.op == .goals)
  require "goals before mode" (goalsBefore.mode? == some .before)
  requireJsonString "goals before input json" "mode" "before" (toJson goalsBeforeInput)
  requireJsonString "goals before broker request json" "mode" "before" (toJson goalsBeforeReq)

  let goalsDefaultInput : Beam.Mcp.GoalsInput := {
    path := "Demo.lean"
    line := 7
    character := 3
  }
  let goalsDefaultReq ← expectOk "goals default tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .goals workspaceId
      (inWorkspace <| toJson goalsDefaultInput)
  let goalsDefault ← expectRequestPayload "goals default tool request" goalsDefaultReq fun
    | .goals request => some request
    | _ => none
  require "goals default omits version" goalsDefault.version?.isNone
  require "goals default mode" (goalsDefault.mode? == some .before)

  let goalsAfterInput : Beam.Mcp.GoalsInput := {
    path := "Demo.lean"
    version? := some 13
    line := 7
    character := 3
    mode? := some .after
  }
  let goalsAfterReq ← expectOk "goals after tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .goals workspaceId
      (inWorkspace <| toJson goalsAfterInput)
  let goalsAfter ← expectRequestPayload "goals after tool request" goalsAfterReq fun
    | .goals request => some request
    | _ => none
  require "goals after op" (goalsAfterReq.op == .goals)
  require "goals after mode" (goalsAfter.mode? == some .after)
  requireJsonString "goals after broker request json" "mode" "after" (toJson goalsAfterReq)

  let todoInput : Beam.Mcp.TodoInput := {
    path := "Demo.lean"
    version? := some 14
    range? := some (.chars { start := { line := 1, character := 0 }, «end» := { line := 8, character := 3 } })
    kinds? := some #[.sorry, .incompleteProof]
  }
  let todoReq ← expectOk "todo tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .todo workspaceId (inWorkspace <| toJson todoInput)
  let todo ← expectRequestPayload "todo tool request" todoReq fun
    | .todo request => some request
    | _ => none
  require "todo op" (todoReq.op == .todo)
  require "todo version" (todo.version? == some 14)
  require "todo range converts 1-based lines to 0-based"
    (todo.range? == some (.chars { start := { line := 0, character := 0 }, «end» := { line := 7, character := 3 } }))
  require "todo kinds" (todo.kinds? == some #[.sorry, .incompleteProof])
  let todoJson := toJson todoInput
  requireJsonString "todo input json" "path" "Demo.lean" todoJson
  requireFieldAbsent "todo input json" "startLine" todoJson
  requireFieldAbsent "todo input json" "root" todoJson
  let wholeFileInput : Beam.Mcp.TodoInput := { path := "Demo.lean", version? := some 14 }
  requireFieldAbsent "whole-file todo input json" "start_line" (toJson wholeFileInput)
  let wholeFileReq ← expectOk "whole-file todo tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .todo workspaceId (inWorkspace <| toJson wholeFileInput)
  let wholeFile ← expectRequestPayload "whole-file todo tool request" wholeFileReq fun
    | .todo request => some request
    | _ => none
  require "whole-file todo has no range" wholeFile.range?.isNone
  let lineRangeJson := Json.mkObj [
    ("path", toJson "Demo.lean"),
    ("start_line", toJson (1 : Nat)),
    ("end_line", toJson (8 : Nat))
  ]
  let lineRangeReq ← expectOk "line-only todo tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .todo workspaceId (inWorkspace lineRangeJson)
  let lineRange ← expectRequestPayload "line-only todo tool request" lineRangeReq fun
    | .todo request => some request
    | _ => none
  require "line-only todo omits version" lineRange.version?.isNone
  require "line-only todo uses TodoRange.lines with 0-based internal lines"
    (lineRange.range? == some (.lines 0 7))
  let partialRange := (toJson wholeFileInput).setObjVal! "start_line" (toJson 1)
  match Beam.Mcp.leanOperationToBrokerRequest .todo workspaceId (inWorkspace partialRange) with
  | .ok _ => throw <| IO.userError "todo accepted a partial range"
  | .error _ => pure ()
  let missingStartCharRange := lineRangeJson.setObjVal! "start_character" (toJson (2 : Nat))
  match Beam.Mcp.leanOperationToBrokerRequest .todo workspaceId (inWorkspace missingStartCharRange) with
  | .ok _ => throw <| IO.userError "todo accepted start_character without end_character"
  | .error _ => pure ()

  let searchInput : Beam.Mcp.SearchInput := {
    path := "Demo.lean"
    query := "add_comm"
    modulePrefix? := some "Nat"
    kind? := some .«theorem»
    limit? := some 5
  }
  let searchReq ← expectOk "search tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .search workspaceId (inWorkspace <| toJson searchInput)
  let search ← expectRequestPayload "search tool request" searchReq fun
    | .search request => some request
    | _ => none
  require "search op" (searchReq.op == .search)
  require "search path" (search.path == "Demo.lean")
  require "search omits version" search.version?.isNone
  require "search query" (search.query == "add_comm")
  require "search modulePrefix" (search.modulePrefix? == some "Nat")
  require "search kind" (search.kind? == some .«theorem»)
  require "search limit" (search.limit? == some 5)
  let searchModuleOnlyReq ← expectOk "search with module_prefix alone" <|
    Beam.Mcp.leanOperationToBrokerRequest .search workspaceId
      (inWorkspace <| Json.mkObj [("path", toJson "Demo.lean"), ("module_prefix", toJson "Demo")])
  let searchModuleOnly ← expectRequestPayload "search module_prefix alone" searchModuleOnlyReq fun
    | .search request => some request
    | _ => none
  require "search module_prefix alone has empty query" (searchModuleOnly.query == "")
  match Beam.Mcp.leanOperationToBrokerRequest .search workspaceId
      (inWorkspace <| Json.mkObj [("path", toJson "Demo.lean"), ("query", toJson "   ")]) with
  | .ok _ => throw <| IO.userError "search accepted blank query without module_prefix"
  | .error _ => pure ()
  match Beam.Mcp.leanOperationToBrokerRequest .search workspaceId
      (inWorkspace <| Json.mkObj [("path", toJson "Demo.lean"), ("query", toJson "Nat"), ("limit", toJson (51 : Nat))]) with
  | .ok _ => throw <| IO.userError "search accepted limit > 50"
  | .error _ => pure ()

  let pathInput : Beam.Mcp.PathInput := { path := "Demo.lean" }
  let closeReq ← expectOk "close tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .close workspaceId (inWorkspace <| toJson pathInput)
  require "close op" (closeReq.op == .close)

  let syncInput : Beam.Mcp.SyncInput := {
    path := "Demo.lean",
    diagnostics? := some .all
  }
  let syncReq ← expectOk "sync tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .sync workspaceId (inWorkspace <| toJson syncInput)
  let sync ← expectRequestPayload "sync tool request" syncReq fun
    | .syncFile request => some request
    | _ => none
  require "sync op" (syncReq.op == .syncFile)
  require "sync diagnostic scope" (sync.diagnosticScope? == some .all)
  require "sync diagnostics in result" (sync.diagnosticsInResult? == some true)
  let syncRefreshInput : Beam.Mcp.SyncInput := {
    syncInput with refresh? := some true
  }
  let syncRefreshReq ← expectOk "sync with refresh=true tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .sync workspaceId (inWorkspace <| toJson syncRefreshInput)
  let syncRefresh ← expectRequestPayload "sync with refresh=true tool request" syncRefreshReq fun
    | .refreshFile request => some request
    | _ => none
  require "sync refresh=true dispatches refreshFile" (syncRefreshReq.op == .refreshFile)
  require "sync refresh=true keeps diagnosticScope" (syncRefresh.diagnosticScope? == some .all)
  let saveInput : Beam.Mcp.SaveInput := {
    path := "Demo.lean",
    diagnosticScope? := some .all
  }
  let saveReq ← expectOk "save tool request" <|
    Beam.Mcp.leanOperationToBrokerRequest .save workspaceId (inWorkspace <| toJson saveInput)
  let save ← expectRequestPayload "save tool request" saveReq fun
    | .saveOlean request => some request
    | _ => none
  require "save op" (saveReq.op == .saveOlean)
  require "save diagnostic scope" (save.diagnosticScope? == some .all)
  let syncJson := toJson syncInput
  requireJsonString "sync input json" "diagnostics" "all" syncJson
  requireFieldAbsent "sync input json" "diagnosticScope" syncJson
  requireFieldAbsent "sync input json" "diagnosticsInResult" syncJson
  requireFieldAbsent "sync input json" "root" syncJson
  let decodedSync ← expectOk "decode sync input" <| fromJson? (α := Beam.Mcp.SyncInput) syncJson
  require "decoded sync diagnostics" (decodedSync.diagnostics? == some .all)
  let saveJson := toJson saveInput
  requireFieldAbsent "save input json" "diagnostics_in_result" saveJson
  let decodedSave ← expectOk "decode save input" <| fromJson? (α := Beam.Mcp.SaveInput) saveJson
  require "decoded save diagnostic scope" (decodedSave.diagnosticScope? == some .all)
  match Beam.Mcp.leanOperationToBrokerRequest .save workspaceId (inWorkspace syncJson) with
  | .ok _ => throw <| IO.userError "save tool accepted sync-only diagnostics"
  | .error err =>
      require "save tool rejection identifies diagnostics"
        (err.contains "diagnostics")

private def checkPublicInputDiagnostics : IO Unit := do
  let position := Json.mkObj [
    ("path", toJson "A.lean"), ("version", toJson (1 : Nat)),
    ("line", toJson (1 : Nat)), ("character", toJson (0 : Nat))]
  let run := position.setObjVal! "text" (toJson "#check Nat")
  let missingVersion := Json.mkObj [
    ("path", toJson "A.lean"), ("line", toJson (1 : Nat)),
    ("character", toJson (0 : Nat)), ("text", toJson "#check Nat")]
  let runNoVersionReq ← expectOk "run_at without version succeeds" <|
    Beam.Lean.Operation.runAt.toBrokerRequest missingVersion
  match runNoVersionReq.payload with
  | .runAt r => require "run_at without version has version? = none" r.version?.isNone
  | _ => throw <| IO.userError "expected run_at payload"
  for badVersion in #[toJson "1", toJson (-1 : Int)] do
    match Beam.Lean.Operation.runAt.toBrokerRequest (missingVersion.setObjVal! "version" badVersion) with
    | .ok _ => throw <| IO.userError s!"run_at accepted invalid version {badVersion.compress}"
    | .error err =>
        require s!"run_at invalid version diagnostic names version: {err}"
          (err.contains "version")
  let cases : Array (Beam.Lean.Operation × Json × String) := #[
    (.runAt, Json.mkObj [], "path: required value is missing (string expected)"),
    (.runAt, run.setObjVal! "path" (toJson (3 : Nat)), "path: string expected"),
    (.runAt, run.setObjVal! "line" (toJson (0 : Nat)), "line: positive integer (1-based line) expected"),
    (.hover, position.setObjVal! "line" (toJson (0 : Nat)), "line: positive integer (1-based line) expected"),
    (.hover, position.setObjVal! "line" (toJson "0"), "line: positive integer (1-based line) expected"),
    (.hover, position.setObjVal! "line" (toJson (-1 : Int)), "line: positive integer (1-based line) expected"),
    (.definition, position.setObjVal! "line" (toJson (0 : Nat)), "line: positive integer (1-based line) expected"),
    (.references, position.setObjVal! "line" (toJson (0 : Nat)), "line: positive integer (1-based line) expected"),
    (.goals, position.setObjVal! "line" (toJson (0 : Nat)), "line: positive integer (1-based line) expected"),
    (.todo, Json.mkObj [("path", toJson "A.lean"), ("start_line", toJson (0 : Nat)), ("end_line", toJson (1 : Nat))],
      "start_line: positive integer (1-based line) expected"),
    (.todo, Json.mkObj [("path", toJson "A.lean"), ("start_line", toJson (1 : Nat)), ("end_line", toJson (0 : Nat))],
      "end_line: positive integer (1-based line) expected"),
    (.definition, position.setObjVal! "character" (toJson false), "character: non-negative integer expected"),
    (.goals, position.setObjVal! "mode" (toJson "unknown"), "mode: 'before' or 'after' expected"),
    (.references, position.setObjVal! "limit" (toJson (0 : Nat)),
      s!"limit: integer between 1 and {Beam.Lean.referencesMaxLimit} expected"),
    (.references, position.setObjVal! "limit" (toJson (Beam.Lean.referencesMaxLimit + 1)),
      s!"limit: integer between 1 and {Beam.Lean.referencesMaxLimit} expected")]
  for (operation, input, expected) in cases do
    match operation.toBrokerRequest input with
    | .ok _ => throw <| IO.userError s!"{operation.key} accepted malformed input: {input.compress}"
    | .error message =>
      require s!"{operation.key} diagnostic uses the public field and expected shape"
        (message == expected)

private def checkTodoScannerLiterals : IO Unit := do
  -- C4 regression table: char literals and raw strings must not desynchronize `sorry` scanning.
  let charQuote := "def q : Char := '\"'\ndef m : String := \"do not sorry here\"\n"
  require "char literal '\"' does not swallow following string"
    (Beam.LSP.Todo.scanSourceTokenSorries charQuote).isEmpty
  let escapedChar := "def e : Char := '\\''\ndef m : String := \"sorry\"\n"
  require "escaped char literal '\\'' does not swallow following string"
    (Beam.LSP.Todo.scanSourceTokenSorries escapedChar).isEmpty
  let rawStrings := "def a := r\"sorry\"\ndef b := r#\"sorry \"still\" sorry\"#\n"
  require "raw strings do not produce false sorries"
    (Beam.LSP.Todo.scanSourceTokenSorries rawStrings).isEmpty
  let primeAndReal := "def x' := sorry\ndef r := sorry\n"
  require "prime identifier and real sorry tokens are still found"
    ((Beam.LSP.Todo.scanSourceTokenSorries primeAndReal).size == 2)

def main : IO Unit := do
  checkToolNames
  checkToolDescriptors
  checkBrokerRequestAdapters
  checkPublicInputDiagnostics
  checkTodoScannerLiterals

end BeamTest.Broker.McpProjectionTest

def main := BeamTest.Broker.McpProjectionTest.main
