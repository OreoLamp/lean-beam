/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Broker.Errors
import Beam.Broker.Metrics
import Beam.Broker.Readiness
import Beam.Broker.StaleDirectDeps
import Beam.Cli.LeanOperation
import Beam.Cli.Output
import Beam.JsonPretty
import Beam.Mcp.Projection
import Beam.Mcp.Protocol
import BeamTest.Broker.JsonAssert

open Lean
open BeamTest.Broker.JsonAssert

namespace BeamTest.Broker.McpProjectionTest

private def expectToolOk (label : String) (result : Except Beam.Output.OutputError Json) : IO Json := do
  match result with
  | .ok value => pure value
  | .error err => throw <| IO.userError s!"{label}: {err.code}: {err.message}"

private def expectToolError (label expectedCode : String) (result : Except Beam.Output.OutputError Json) :
    IO Beam.Output.OutputError := do
  match result with
  | .ok json =>
      throw <| IO.userError s!"{label}: expected error {expectedCode}, got {json.compress}"
  | .error err =>
      if err.code != expectedCode then
        throw <| IO.userError s!"{label}: expected error {expectedCode}, got {err.code}: {err.message}"
      pure err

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

/-- Minimal valid MCP arguments for each Lean tool, used to build the production broker request. -/
private def sampleToolArguments : Beam.Lean.Operation → Json
  | .runAt => Json.mkObj [("path", toJson ("Demo.lean" : String)), ("line", toJson (1 : Nat)), ("character", toJson (0 : Nat)), ("text", toJson ("rfl" : String))]
  | .hover | .definition | .references | .goals =>
      Json.mkObj [("path", toJson ("Demo.lean" : String)), ("line", toJson (1 : Nat)), ("character", toJson (0 : Nat))]
  | .search => Json.mkObj [("path", toJson ("Demo.lean" : String)), ("query", toJson ("Nat" : String))]
  | .todo | .sync | .save | .close => Json.mkObj [("path", toJson ("Demo.lean" : String))]

/--
Project through the production MCP path: decode sample arguments into the broker request a tool
would dispatch, then project the response for that request.
-/
private def normalizeBrokerResponse
    (tool : Beam.Mcp.ToolName)
    (resp : Beam.Broker.Response)
    (workspaceRoot? : Option System.FilePath := none) : Except Beam.Output.OutputError Json :=
  match tool with
  | .leanOperation op =>
      match Beam.Mcp.leanOperationToBrokerRequest op "local:/repo" (sampleToolArguments op) with
      | .ok req => (Beam.Mcp.normalizeBrokerResponseForRequest req resp workspaceRoot?).map (·.toJson)
      | .error err => .error <| Beam.Output.OutputError.invalidInput s!"sample {op.key} arguments: {err}"
  | .beamVersion | .leanDropWorkspace => Beam.Output.projectResponse .opaque resp workspaceRoot?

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
  require "tool descriptor count tracks tool name count"
    (Beam.Mcp.toolDescriptors.size == Beam.Mcp.toolNames.size)
  let mut seenToolKeys : Array String := #[]
  for tool in Beam.Mcp.toolNames do
    require s!"duplicate MCP tool name {tool.key}" (!seenToolKeys.contains tool.key)
    seenToolKeys := seenToolKeys.push tool.key
    let decoded ← expectOk s!"decode generated tool key {tool.key}" <|
      fromJson? (α := Beam.Mcp.ToolName) (Json.str tool.key)
    require s!"generated tool key should decode back to {repr tool}" (decoded == tool)
  require "Lean operation tool names track curated MCP operation surface"
    (Beam.Mcp.ToolName.leanOperationTools.size == Beam.Lean.Operation.all.size)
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
  require "references defaults limit to 50" (references.limit? == some Beam.Lean.referencesDefaultLimit)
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

private def checkRunAtNormalization : IO Unit := do
  let semanticFailure := Json.mkObj [
    ("success", toJson false),
    ("messages", toJson (#[] : Array Beam.LSP.RunAt.Message)),
    ("traces", toJson (#[] : Array String))
  ]
  let normalizedFailure ← expectToolOk "normalize semantic failure" <|
    normalizeBrokerResponse (.leanOperation .runAt)
      (Beam.Broker.Response.success semanticFailure)
  requireJsonBool "semantic failure result" "success" false normalizedFailure
  requireFieldAbsent "semantic failure result" "next_handle" normalizedFailure
  requireFieldAbsent "semantic failure result" "proof_state" normalizedFailure
  requireFieldAbsent "semantic failure result" "ok" normalizedFailure
  requireFieldAbsent "semantic failure result" "handle" normalizedFailure
  requireFieldAbsent "semantic failure result" "proofState" normalizedFailure

  let openGoal : Beam.LSP.Lib.ProofState := {
    goals := #[{
      userName? := some "main"
      hyps := #[{ names := #["h"], type := "Nat" }]
      target := "True"
    }]
  }
  let successfulGoalProbe := Json.mkObj [
    ("success", toJson true),
    ("messages", toJson (#[] : Array Beam.LSP.RunAt.Message)),
    ("traces", toJson (#[] : Array String)),
    ("proofState", toJson openGoal)
  ]
  let normalizedGoal ← expectToolOk "normalize successful runAt with an open goal" <|
    normalizeBrokerResponse (.leanOperation .runAt)
      (Beam.Broker.Response.success successfulGoalProbe)
  requireJsonBool "successful runAt with an open goal" "success" true normalizedGoal
  requireFieldAbsent "successful runAt omits empty messages" "messages" normalizedGoal
  requireFieldAbsent "successful runAt omits empty traces" "traces" normalizedGoal
  let proofState ← requireObjVal "successful runAt with an open goal" "proof_state" normalizedGoal
  let goals ← IO.ofExcept <| proofState.getObjValAs? (Array String) "goals"
  require "successful runAt renders compact Lean-native goal string"
    (goals == #["case main\nh : Nat\n⊢ True"])

  discard <| expectToolError "malformed runAt result without required success" "invalidResult" <|
    normalizeBrokerResponse (.leanOperation .runAt)
      (Beam.Broker.Response.success <| Json.mkObj [])

  let successWithHandle := Json.mkObj [
    ("success", toJson true),
    ("messages", toJson (#[] : Array Beam.LSP.RunAt.Message)),
    ("traces", toJson (#[] : Array String)),
    ("handle", toJson sampleBrokerHandle)
  ]
  let normalizedHandle ← expectToolOk "normalize handle result" <|
    normalizeBrokerResponse (.leanOperation .runAt) <|
      ((Beam.Broker.Response.success successWithHandle).withFileProgress
        { updates := 2, done := true })
  let nextHandle ← requireObjVal "handle result" "next_handle" normalizedHandle
  requireJsonString "next handle" "session" "session" nextHandle
  let rawHandle ← requireObjVal "next handle" "raw" nextHandle
  requireJsonString "next handle raw" "value" "raw-handle" rawHandle
  requireFieldAbsent "handle result" "file_progress" normalizedHandle
  requireFieldAbsent "completed handle result omits done document_progress" "document_progress" normalizedHandle
  requireFieldAbsent "handle result" "client_request_id" normalizedHandle
  requireFieldAbsent "handle result" "handle" normalizedHandle
  let incompleteHandle ← expectToolOk "normalize incomplete handle result" <|
    normalizeBrokerResponse (.leanOperation .runAt) <|
      ((Beam.Broker.Response.success successWithHandle).withFileProgress
        { updates := 1, done := false })
  let incompleteProgress ← requireObjVal "incomplete handle result" "document_progress" incompleteHandle
  requireJsonBool "incomplete handle document progress" "done" false incompleteProgress

private def sampleSyncResult : Beam.Broker.SyncFileResult := {
  path := "Demo.lean"
  version := 7
  diagnostics := {
    counts := { error := 1, warning := 1 }
    items? := some #[{
      path := "Demo.lean"
      uri := "file:///repo/Demo.lean"
      version? := some 7
      severity? := some .warning
      range := { start := { line := 1, character := 2 }, «end» := { line := 1, character := 5 } }
      message := "unused variable"
    }]
  }
  readiness := {
    saveReady := false
    reason := "documentErrors"
    blockingErrorCount := 1
    blockingMessages := #[{
      message := "declaration has errors"
      saveBlocking := true
    }]
  }
}

private def checkCrossSurfaceResultParity : IO Unit := do
  let progress : Beam.Broker.SyncFileProgress := {
    updates := 4, done := true, rangeStartLine? := some 1, rangeEndLine? := some 20
  }
  let syncResponse := (Beam.Broker.Response.success <| toJson sampleSyncResult).withFileProgress progress
  let mcpSyncTyped ←
    match Beam.Output.projectResponseTyped (.broker .syncFile) syncResponse with
    | .ok projected => pure projected
    | .error err => throw <| IO.userError s!"MCP sync result failed: {err.code}: {err.message}"
  let workspaceRoot := System.FilePath.mk "/repo"
  let mcpSyncEnvelope := Beam.Mcp.callToolProjectedResult mcpSyncTyped
  requireJsonBool "MCP sync envelope" "isError" false mcpSyncEnvelope
  let mcpContent ← IO.ofExcept <| mcpSyncEnvelope.getObjValAs? (Array Json) "content"
  require "MCP success has a single content block" (mcpContent.size == 1)
  let some mcpTextContent := mcpContent[0]?
    | throw <| IO.userError "MCP sync content block missing"
  requireJsonString "MCP sync content block" "type" "text" mcpTextContent
  let cliSyncEnvelope ← expectToolOk "CLI sync result" <|
    (Beam.Cli.prepareOperationResponse (.broker .syncFile) syncResponse
      (some "parity-request") (some workspaceRoot)).map (·.json)
  requireJsonBool "CLI sync envelope" "ok" true cliSyncEnvelope
  requireJsonString "CLI sync envelope" "client_request_id" "parity-request" cliSyncEnvelope
  let cliSync ← requireObjVal "CLI sync envelope" "result" cliSyncEnvelope
  requireFieldAbsent "MCP sync envelope omits duplicate structuredContent" "structuredContent" mcpSyncEnvelope
  let mcpText ← IO.ofExcept <| mcpTextContent.getObjValAs? String "text"
  require "MCP sync text includes version and save_ready without echoing path"
    (mcpText.startsWith "v7\nsave_ready: false\n")
  let cliWorkspace ← requireObjVal "CLI sync result" "workspace" cliSync
  requireJsonString "CLI sync workspace" "root" "/repo" cliWorkspace
  requireFieldAbsent "CLI sync result" "client_request_id" cliSync
  requireFieldAbsent "CLI completed sync omits done document_progress" "document_progress" cliSync
  let readiness ← requireObjVal "shared sync result" "readiness" cliSync
  requireFieldAbsent "shared readiness" "saveReady" readiness
  requireFieldAbsent "shared readiness" "blockingErrorCount" readiness
  requireJsonInt "shared readiness" "blocking_error_count" 1 readiness
  let diagnostics ← requireObjVal "shared sync result" "diagnostics" cliSync
  let items ← IO.ofExcept <| diagnostics.getObjValAs? (Array Json) "items"
  let some item := items[0]?
    | throw <| IO.userError "shared sync result lost its diagnostic"
  requireJsonString "shared diagnostic severity" "severity" "warning" item
  let range ← requireObjVal "shared diagnostic" "range" item
  let start ← requireObjVal "shared diagnostic range" "start" range
  requireJsonInt "shared diagnostic range start" "line" 2 start
  requireJsonInt "shared diagnostic range start" "character" 2 start

  let sampleSave : Beam.Broker.SaveOleanResult := {
    module := "Demo"
    sourceHash := "abc"
    olean := "/tmp/Demo.olean"
    ilean := "/tmp/Demo.ilean"
    c := "/tmp/Demo.c"
    trace := "/tmp/Demo.olean.trace"
    oleanServer? := some "/tmp/Demo.olean.server"
    irSig? := some "/tmp/Demo.ir.sig"
    sync := sampleSyncResult
  }
  let saveResponse := (Beam.Broker.Response.success <| toJson sampleSave).withFileProgress progress
  let mcpSave ← expectToolOk "MCP save result" <|
    normalizeBrokerResponse (.leanOperation .save) saveResponse
  let cliSaveEnvelope ← expectToolOk "CLI save result" <|
    (Beam.Cli.prepareOperationResponse (.broker .saveOlean) saveResponse).map (·.json)
  let cliSave ← requireObjVal "CLI save envelope" "result" cliSaveEnvelope
  require "CLI and MCP save projections have identical decoded results" (cliSave == mcpSave)
  requireFieldAbsent "shared save result" "sourceHash" cliSave
  requireJsonString "shared save result" "source_hash" "abc" cliSave

  let closeSaveResponse := (Beam.Broker.Response.success <|
    toJson ({ saved := sampleSave } : Beam.Broker.CloseSaveResult)).withFileProgress progress
  let mcpCloseSave ← expectToolOk "MCP close-save result" <|
    Beam.Output.projectResponse .closeSave closeSaveResponse
  let cliCloseSaveEnvelope ← expectToolOk "CLI close-save result" <|
    (Beam.Cli.prepareOperationResponse .closeSave closeSaveResponse).map (·.json)
  let cliCloseSave ← requireObjVal "CLI close-save envelope" "result" cliCloseSaveEnvelope
  require "CLI and MCP close-save projections have identical decoded results"
    (cliCloseSave == mcpCloseSave)

  let semanticFailure := Beam.Broker.Response.success <| Json.mkObj [
    ("success", toJson false),
    ("messages", toJson (#[] : Array Beam.LSP.RunAt.Message)),
    ("traces", toJson (#[] : Array String))
  ]
  let mcpFailure ← expectToolOk "MCP semantic failure" <|
    normalizeBrokerResponse (.leanOperation .runAt) semanticFailure
  let cliFailureEnvelope ← expectToolOk "CLI semantic failure" <|
    (Beam.Cli.prepareOperationResponse (.broker .runAt) semanticFailure).map (·.json)
  let cliFailure ← requireObjVal "CLI semantic failure envelope" "result" cliFailureEnvelope
  require "CLI and MCP preserve semantic failure as an operation result" (cliFailure == mcpFailure)
  requireFieldAbsent "semantic failure" "proof_state" cliFailure
  requireFieldAbsent "semantic failure" "next_handle" cliFailure

  requireFieldAbsent "unrequested profile" "profile" cliFailure
  let profiledResult : Beam.LSP.RunAt.Result := {
    success := false
    profile? := some {
      elapsedNs := 35_500_000
      spans := #[
        { thread := 7, category := "Kernel", tag := "", startNs := 22_747_214, stopNs := 34_773_273,
          label? := some "typechecking declarations [demo]" },
        { parent? := some 0, thread := 7, category := "tactic", tag := "simp",
          startNs := 22_762_243, stopNs := 34_733_818, label? := some "simp", range? := some {
            start := { line := 0, character := 0 }, «end» := { line := 0, character := 4 } } },
        { parent? := some 1, thread := 99, category := "Meta.synthInstance", tag := "",
          startNs := 24_500_000, stopNs := 24_600_000, label? := some "CharZero ℚ" }
      ]
    }
  }
  let profiledResponse := Beam.Broker.Response.success <| toJson profiledResult
  let mcpProfile ← expectToolOk "MCP profiled failure" <|
    normalizeBrokerResponse (.leanOperation .runAt) profiledResponse
  let cliProfileEnvelope ← expectToolOk "CLI profiled failure" <|
    (Beam.Cli.prepareOperationResponse (.broker .runAt) profiledResponse).map (·.json)
  let cliProfile ← requireObjVal "CLI profiled envelope" "result" cliProfileEnvelope
  require "CLI/MCP profile parity" (cliProfile == mcpProfile)
  requireJsonBool "profiled semantic failure" "success" false cliProfile
  let profile ← requireObjVal "profiled result" "profile" cliProfile
  requireFieldAbsent "public profile" "elapsedNs" profile
  requireFieldAbsent "public profile" "thresholdMs" profile
  requireFieldAbsent "public profile" "initialThresholdMs" profile
  requireFieldAbsent "no legacy threshold alias" "threshold_ms" profile
  requireFieldAbsent "no profile version metadata" "schema_version" profile
  requireFieldAbsent "no profile boundary metadata" "boundary" profile
  require "elapsed wall clock preserved" ((← requireObjVal "profile" "elapsed_ms" profile).compress == "35.5")
  requireJsonInt "initial profiling threshold" "initial_threshold_ms" 1 profile
  requireJsonBool "profile boundedness" "truncated" false profile
  let spans ← IO.ofExcept <| profile.getObjValAs? (Array Json) "spans"
  require "profile spans preserved including the small tail" (spans.size == 3)
  requireFieldAbsent "root span" "parent" spans[0]!
  requireFieldAbsent "root span" "range" spans[0]!
  requireFieldAbsent "public span" "startNs" spans[1]!
  requireFieldAbsent "public span" "stopNs" spans[1]!
  requireJsonInt "child span" "parent" 0 spans[1]!
  requireJsonInt "first thread" "thread" 0 spans[0]!
  requireJsonInt "same thread" "thread" 0 spans[1]!
  requireJsonInt "second thread" "thread" 1 spans[2]!
  requireFieldAbsent "empty raw tag" "tag" spans[0]!
  requireJsonString "nonempty raw tag" "tag" "simp" spans[1]!
  -- Independent duration rounding would put the child end at 34.8 and the parent end at 34.7.
  for (i, start, duration) in [(0, "22.7", "12.1"), (1, "22.8", "11.9")] do
    require "exact decimal start" ((← requireObjVal "span" "start_ms" spans[i]!).compress == start)
    require "duration from endpoints" ((← requireObjVal "span" "duration_ms" spans[i]!).compress == duration)
  requireFieldAbsent "raw span does not duplicate the summary label" "label" spans[0]!
  let summary ← requireObjVal "profile" "summary" profile
  let top ← IO.ofExcept <| summary.getObjValAs? (Array Json) "top_spans"
  let phases ← IO.ofExcept <| summary.getObjValAs? (Array Json) "phase_spans"
  require "summary groups chains and keeps only observed phases" (top.size == 1 && phases.size == 1)
  requireJsonInt "top span reference" "span" 0 top[0]!
  requireJsonString "summary uses Lean label" "label" "typechecking declarations [demo]" top[0]!
  requireJsonString "summary phase category" "category" "Kernel" phases[0]!
  require "overlapping summary views refer to the same observation"
    ((← requireObjVal "outer" "span" top[0]!) == (← requireObjVal "phase" "span" phases[0]!))
  requireFieldAbsent "empty summary tag is omitted" "tag" top[0]!
  let inner ← requireObjVal "grouped top span" "inner_span" top[0]!
  requireJsonInt "substantial inner member, not the tiny leaf" "span" 1 inner
  requireJsonString "nonempty summary tag retained" "tag" "simp" inner
  requireJsonString "inner endpoint label" "label" "simp" inner
  require "outer measurement is not attributed to the inner endpoint"
    ((← requireObjVal "outer" "duration_ms" top[0]!) == (← requireObjVal "raw outer" "duration_ms" spans[0]!) &&
      (← requireObjVal "inner" "duration_ms" inner) == (← requireObjVal "raw inner" "duration_ms" spans[1]!))
  requireFieldAbsent "phase is an individual observation" "inner_span" phases[0]!
  requireJsonInt "all descendants collapsed, including the undisplayed tail" "collapsed_spans" 2 summary
  requireJsonInt "all retained spans shown" "omitted_from_top" 0 summary

  let emptyProfile := Beam.Broker.Response.success <| toJson ({
    profile? := some { elapsedNs := 0 }
  } : Beam.LSP.RunAt.Result)
  let projectedEmpty ← expectToolOk "empty profiling evidence" <|
    normalizeBrokerResponse (.leanOperation .runAt) emptyProfile
  let emptyEvidence ← requireObjVal "empty profile" "profile" projectedEmpty
  require "known empty spans retained" ((← requireObjVal "empty profile" "spans" emptyEvidence) == Json.arr #[])
  let emptySummary ← requireObjVal "empty profile" "summary" emptyEvidence
  require "known empty top spans retained" ((← requireObjVal "empty summary" "top_spans" emptySummary) == Json.arr #[])
  require "unobserved phases are not invented" ((← requireObjVal "empty summary" "phase_spans" emptySummary) == Json.arr #[])
  requireJsonInt "empty summary omission count" "omitted_from_top" 0 emptySummary
  requireJsonInt "empty summary collapsed count" "collapsed_spans" 0 emptySummary

  let smallChild := Beam.Broker.Response.success <| toJson ({
    profile? := some { elapsedNs := 10_000_000, spans := #[
      { thread := 0, category := "outer", tag := "", startNs := 0, stopNs := 10_000_000 },
      { thread := 0, parent? := some 0, category := "small", tag := "", startNs := 1_000_000, stopNs := 2_000_000 }] }
  } : Beam.LSP.RunAt.Result)
  let smallPublic ← expectToolOk "chain with no substantial descendant" <|
    normalizeBrokerResponse (.leanOperation .runAt) smallChild
  let smallProfile ← requireObjVal "small child profile" "profile" smallPublic
  let smallSummary ← requireObjVal "small child profile" "summary" smallProfile
  let smallTop ← IO.ofExcept <| smallSummary.getObjValAs? (Array Json) "top_spans"
  require "chain stays grouped" (smallTop.size == 1)
  requireFieldAbsent "small leaf is not presented as the inner step" "inner_span" smallTop[0]!
  requireJsonInt "undisplayed child still counted" "collapsed_spans" 1 smallSummary
  requireJsonInt "no retained member omitted from the group" "omitted_from_top" 0 smallSummary

  let manySpans : Array Beam.LSP.RunAt.Profile.Span := (Array.range 13).map fun i => {
    thread := 0, category := if i == 0 then "Kernel" else "step", tag := ""
    startNs := 0, stopNs := (i + 1) * 1_000_000 }
  let manyResponse := Beam.Broker.Response.success <| toJson ({
    profile? := some { elapsedNs := 20_000_000, spans := manySpans }
  } : Beam.LSP.RunAt.Result)
  let manyPublic ← expectToolOk "more retained spans than top entries" <|
    normalizeBrokerResponse (.leanOperation .runAt) manyResponse
  let manyProfile ← requireObjVal "many spans" "profile" manyPublic
  let manySummary ← requireObjVal "many spans" "summary" manyProfile
  let manyTop ← IO.ofExcept <| manySummary.getObjValAs? (Array Json) "top_spans"
  let manyPhases ← IO.ofExcept <| manySummary.getObjValAs? (Array Json) "phase_spans"
  require "top list bounded independently of phase list" (manyTop.size == 10 && manyPhases.size == 1)
  requireJsonInt "largest span first" "span" 12 manyTop[0]!
  requireJsonInt "small phase remains available outside top list" "span" 0 manyPhases[0]!
  requireJsonInt "exact retained omission count excludes phase view" "omitted_from_top" 3 manySummary
  requireJsonInt "independent spans are not collapsed" "collapsed_spans" 0 manySummary
  requireFieldAbsent "unavailable header is not invented" "label" manyTop[0]!
  requireJsonBool "top selection alone does not imply truncated evidence" "truncated" false manyProfile

  let emptySync := Beam.Broker.Response.success <| toJson ({
    path := "Clean.lean",
    version := 1
    diagnostics := { counts := {} }
    readiness := { saveReady := true, reason := "ok" }
  } : Beam.Broker.SyncFileResult)
  let mcpEmpty ← expectToolOk "MCP empty sync" <|
    normalizeBrokerResponse (.leanOperation .sync) emptySync
  let cliEmptyEnvelope ← expectToolOk "CLI empty sync" <|
    (Beam.Cli.prepareOperationResponse (.broker .syncFile) emptySync).map (·.json)
  let cliEmpty ← requireObjVal "CLI empty sync envelope" "result" cliEmptyEnvelope
  require "empty sync result parity" (cliEmpty == mcpEmpty)
  let emptyReadiness ← requireObjVal "empty sync result" "readiness" cliEmpty
  requireJsonBool "empty sync readiness" "save_ready" true emptyReadiness
  requireFieldAbsent "empty sync omits ok reason" "reason" emptyReadiness
  requireFieldAbsent "empty sync omits zero blocking_error_count" "blocking_error_count" emptyReadiness
  requireFieldAbsent "empty sync omits empty blocking_diagnostics" "blocking_diagnostics" emptyReadiness
  requireFieldAbsent "empty sync omits empty blocking_messages" "blocking_messages" emptyReadiness
  requireFieldAbsent "empty sync omits zero-count diagnostics" "diagnostics" cliEmpty

  let incompleteProgress : Beam.Broker.SyncFileProgress := { updates := 1, done := false }
  let arrayResponse := (Beam.Broker.Response.success <| Json.arr #[toJson (7 : Nat)])
    |>.withFileProgress incompleteProgress
  let mcpArray ← expectToolOk "MCP array result with progress" <|
    normalizeBrokerResponse .beamVersion arrayResponse
  let cliArrayEnvelope ← expectToolOk "CLI array result with progress" <|
    (Beam.Cli.prepareOperationResponse .opaque arrayResponse).map (·.json)
  let cliArray ← requireObjVal "CLI array response" "result" cliArrayEnvelope
  require "MCP and CLI safely wrap non-object results carrying progress" (mcpArray == cliArray)
  let wrappedArray ← IO.ofExcept <| cliArray.getObjValAs? (Array Json) "value"
  require "non-object result payload is retained" (wrappedArray == #[toJson (7 : Nat)])
  discard <| requireObjVal "array result progress" "document_progress" cliArray

  let arrayWithoutProgress := Beam.Broker.Response.success <| Json.arr #[toJson (8 : Nat)]
  let mcpPlainArray ← expectToolOk "MCP array result without progress" <|
    normalizeBrokerResponse .beamVersion arrayWithoutProgress
  let cliPlainArrayEnvelope ← expectToolOk "CLI array result without progress" <|
    (Beam.Cli.prepareOperationResponse .opaque arrayWithoutProgress).map (·.json)
  let cliPlainArray ← requireObjVal "CLI array response without progress" "result" cliPlainArrayEnvelope
  require "array result shape is consistent without progress" (mcpPlainArray == cliPlainArray)
  let wrappedPlainArray ← IO.ofExcept <| cliPlainArray.getObjValAs? (Array Json) "value"
  require "array payload is retained without progress" (wrappedPlainArray == #[toJson (8 : Nat)])
  requireFieldAbsent "array result without progress" "document_progress" cliPlainArray

/-- Exercise Lean's clock representation, the worker's label selection and the broker JSON
round trip together. Equal endpoints and equal durations must survive that boundary. -/
private def checkProfileWireRoundTrip : IO Unit := do
  let origin := 36_000_000_000_000
  let clock := fun (ns : Nat) => (origin + ns).toFloat / 1_000_000_000
  let publicProfile := fun (origin intervalNs : Nat) (traces : PersistentArray TraceElem) => do
    let profile ← Beam.LSP.RunAt.Profile.collectWithLabels (pure () : IO Unit) origin
      (origin + intervalNs) #[{tid := 1, traces}] ""
    let result : Beam.LSP.RunAt.Result := {success := true, profile? := some profile}
    let response := Beam.Broker.Response.success (toJson result)
    let json ← expectToolOk "profile wire round trip" <|
      normalizeBrokerResponse (.leanOperation .runAt) response
    return (profile, ← requireObjVal "public result" "profile" json)

  -- The same stop falls exactly halfway between 49.9 and 50.0 ms. Reconstructing it
  -- from separately serialized start and duration used to put the child outside the parent.
  let node := fun start children => MessageData.trace
    {cls := `step, startTime := clock start, stopTime := clock 49_950_000} "step" children
  let (_, profile) ← publicProfile origin 55_000_000 (({} : PersistentArray TraceElem).push
    {ref := .missing, msg := node 237 #[node 374 #[]]})
  let spans ← IO.ofExcept (profile.getObjValAs? (Array Json) "spans")
  require "both spans survive projection" (spans.size == 2)
  requireJsonInt "nested child" "parent" 0 spans[1]!
  for span in spans do
    require "rounded start" ((← requireObjVal "span" "start_ms" span).compress == "0")
    require "shared rounded stop" ((← requireObjVal "span" "duration_ms" span).compress == "50")

  -- At long uptimes Lean's Float clock can lose nanoseconds at the request boundary.
  -- A span ending at that boundary must still end at elapsed_ms on either side of a display tie.
  let longUptime := 12_000_000_000_000_000
  for (interval, expectedEnd) in [(49_949_999, "49.9"), (49_950_000, "50")] do
    let stop := longUptime + interval
    let msg := MessageData.trace {
      cls := `step, startTime := longUptime.toFloat / 1e9
      stopTime := stop.toFloat / 1e9} "whole interval" #[]
    let trace := ({} : PersistentArray TraceElem).push {ref := .missing, msg}
    let (_, responseProfile) ← publicProfile longUptime interval trace
    let elapsed ← requireObjVal "public profile" "elapsed_ms" responseProfile
    let spans ← IO.ofExcept (responseProfile.getObjValAs? (Array Json) "spans")
    require "request time is rounded to tenths" (elapsed.compress == expectedEnd)
    require "span starts at request origin" ((← requireObjVal "span" "start_ms" spans[0]!).compress == "0")
    require "span ends at request stop" ((← requireObjVal "span" "duration_ms" spans[0]!) == elapsed)

  -- Eleven equally long roots cross the top-ten cutoff. Only the last is a phase.
  -- Float JSON used to change which ten roots won the tie after labels had been rendered.
  let mut traces : PersistentArray TraceElem := {}
  for i in [:11] do
    let start := i * 5_000_000
    let msg := MessageData.trace {
      cls := if i == 10 then `Kernel else `step
      startTime := clock start, stopTime := clock (start + 2_000_000)} (m!"step {i}") #[]
    traces := traces.push {ref := .missing, msg}
  let (worker, profile) ← publicProfile origin 55_000_000 traces
  let summary ← requireObjVal "public profile" "summary" profile
  let top ← IO.ofExcept (summary.getObjValAs? (Array Json) "top_spans")
  let phases ← IO.ofExcept (summary.getObjValAs? (Array Json) "phase_spans")
  let index := fun (entry : Json) => IO.ofExcept (entry.getObjValAs? Nat "span")
  require "top tie uses original trace order" ((← top.mapM index) == Array.range 10)
  require "phase outside the top list" ((← phases.mapM index) == #[10])
  let mut publicLabels := Array.replicate worker.spans.size (none : Option String)
  for entry in top ++ phases do
    let i ← index entry
    let label ← IO.ofExcept (entry.getObjValAs? String "label")
    require "public label identifies the selected trace" (label == s!"step {i}")
    publicLabels := publicLabels.set! i (some label)
  require "every worker label lands on its public entry" (worker.spans.map (·.label?) == publicLabels)

private def checkProfileLabelOmission : IO Unit := do
  -- Repeated display text is noise, but distinct indices, tags and costs remain evidence.
  -- Equal clipped previews in particular do not establish equivalent underlying operations.
  let clippedLabel := ("".pushn 'λ' 159) ++ "…"
  let labelCases : Array (String × Option String × Option String × Option String) := #[
    ("equal", some "grind", some "grind", none),
    ("clipped-equal", some clippedLabel, some clippedLabel, none),
    ("different", some "simp", some "grind", some "grind"),
    ("missing-outer", none, some "grind", some "grind"),
    ("missing-inner", some "grind", none, none),
    ("both-missing", none, none, none)]
  for (name, outerLabel?, innerLabel?, expectedInnerLabel?) in labelCases do
    try
      let response := Beam.Broker.Response.success <| toJson ({
        profile? := some { elapsedNs := 130_000_000, spans := #[
          { thread := 0, category := "Elab.step", tag := "Lean.Parser.Tactic.tacticSeq",
            startNs := 0, stopNs := 100_000_000, label? := outerLabel? },
          { thread := 0, parent? := some 0, category := "Elab.step", tag := "Lean.Parser.Tactic.grind",
            startNs := 10_000_000, stopNs := 70_000_000, label? := innerLabel? },
          { thread := 0, category := "Kernel", tag := "", startNs := 100_000_000, stopNs := 130_000_000,
            label? := some "grind" }] }
      } : Beam.LSP.RunAt.Result)
      let mcp ← expectToolOk "MCP profile label omission" <|
        normalizeBrokerResponse (.leanOperation .runAt) response
      let cliEnvelope ← expectToolOk "CLI profile label omission" <|
        (Beam.Cli.prepareOperationResponse (.broker .runAt) response).map (·.json)
      let cli ← requireObjVal "CLI label omission envelope" "result" cliEnvelope
      require "CLI/MCP profile label omission parity" (cli == mcp)
      let p ← requireObjVal "label omission result" "profile" cli
      let s ← requireObjVal "label omission profile" "summary" p
      let tops ← IO.ofExcept <| s.getObjValAs? (Array Json) "top_spans"
      let phaseEntries ← IO.ofExcept <| s.getObjValAs? (Array Json) "phase_spans"
      let child ← requireObjVal "distinct inner measurement retained" "inner_span" tops[0]!
      match outerLabel? with
      | some label => requireJsonString "outer label retained" "label" label tops[0]!
      | none => requireFieldAbsent "missing outer label not invented" "label" tops[0]!
      match expectedInnerLabel? with
      | some label => requireJsonString "distinct or only available inner label retained" "label" label child
      | none => requireFieldAbsent "repeated or unavailable inner label omitted" "label" child
      requireJsonInt "distinct inner index retained" "span" 1 child
      requireJsonString "distinct inner tag retained" "tag" "Lean.Parser.Tactic.grind" child
      require "distinct inner duration retained" ((← requireObjVal "inner" "duration_ms" child).compress == "60")
      require "outer duration retained" ((← requireObjVal "outer" "duration_ms" tops[0]!).compress == "100")
      require "independent phase keeps its label in both views" (phaseEntries[0]! == tops[1]!)
      requireJsonString "independent phase label retained" "label" "grind" phaseEntries[0]!
      requireJsonInt "label omission does not alter grouping" "collapsed_spans" 1 s
      requireJsonInt "label omission does not alter retained omissions" "omitted_from_top" 0 s
      requireJsonBool "label omission does not truncate evidence" "truncated" false p
      let raw ← IO.ofExcept <| p.getObjValAs? (Array Json) "spans"
      require "raw spans retained" (raw.size == 3)
      requireJsonInt "raw parent retained" "parent" 0 raw[1]!
      require "raw inner duration retained" ((← requireObjVal "raw inner" "duration_ms" raw[1]!).compress == "60")
    catch error =>
      throw <| IO.userError s!"profile label omission ({name}): {error}"

private def checkProjectionFailureEvidence : IO Unit := do
  let partialReceipt := Json.mkObj [("module", toJson "Main"), ("sourceHash", toJson "saved")]
  let cases : Array (Beam.Output.Operation × Json) := #[
    (.broker .saveOlean, partialReceipt),
    (.closeSave, Json.mkObj [("closed", toJson true), ("saved", partialReceipt)])
  ]
  for (operation, receipt) in cases do
    let response := (Beam.Broker.Response.success receipt).withFileProgress { updates := 2, done := true }
    let mcpError ← expectToolError "MCP projection receipt evidence" "invalidResult" <|
      Beam.Output.projectResponse operation response
    let cliOutputError ← expectToolError "CLI projection receipt evidence" "invalidResult" <|
      (Beam.Cli.prepareOperationResponse operation response).map (·.json)
    let cliFailure := Beam.Cli.operationOutputFailure response cliOutputError
    let cliEnvelope := Beam.Cli.prepareFailureResponse cliFailure |>.json
    requireJsonBool "CLI projection failure envelope" "ok" false cliEnvelope
    let cliError ← requireObjVal "CLI projection failure envelope" "error" cliEnvelope
    require "projection failure parity" (mcpError.json == cliError)
    let data ← requireObjVal "projection failure" "data" cliError
    let observed ← requireObjVal "projection failure data" "observed_response" data
    require "projection failure retains typed observed receipt" (observed == toJson response)
    let progress ← requireObjVal "projection failure" "document_progress" cliError
    requireJsonBool "projection failure progress" "done" true progress

private def checkExplicitResultScope : IO Unit := do
  let globalRequest := Beam.Broker.Request.stats
  let localRequest := { globalRequest with workspaceId? := some "local:/repo" }
  require "global stats scope comes from request"
    (Beam.Output.Operation.ofRequest globalRequest == .globalStats)
  require "workspace stats scope comes from request"
    (Beam.Output.Operation.ofRequest localRequest == .workspaceStats)
  let workspaceStatsEntry := Json.mkObj [
    ("id", toJson "local:/repo"), ("root", toJson "/repo"),
    ("session", Json.mkObj [("active", toJson false)]),
    ("metrics", Beam.Broker.workspaceMetricsJson {})
  ]
  let globalStats := Json.mkObj [
    ("uptimeMs", toJson (1 : Nat)),
    ("workspaces", Json.mkObj [("local:/repo", workspaceStatsEntry)]),
    ("daemonIdentity", toJson ({ daemonId := "test", configHash := "config" } : Beam.Broker.DaemonIdentity))
  ]
  let localStats := workspaceStatsEntry.setObjVal! "uptimeMs" (toJson (1 : Nat))
  let projected ← expectToolOk "global stats projection" <|
    Beam.Output.projectResponse .globalStats (.success globalStats)
  let identity ← requireObjVal "global stats" "daemon_identity" projected
  requireJsonString "stats identity" "daemon_id" "test" identity
  discard <| expectToolOk "workspace stats projection" <|
    Beam.Output.projectResult .workspaceStats localStats
  discard <| expectToolOk "global workspace stats entry projection" <|
    Beam.Output.projectResult .globalStats globalStats
  discard <| expectToolError "global payload cannot masquerade as workspace stats" "invalidResult" <|
    Beam.Output.projectResult .workspaceStats globalStats
  discard <| expectToolError "workspace payload cannot masquerade as global stats" "invalidResult" <|
    Beam.Output.projectResult .globalStats localStats
  discard <| expectToolError "scoped stats require producer uptime" "invalidResult" <|
    Beam.Output.projectResult .workspaceStats workspaceStatsEntry
  let unexpectedNestedScopeFields := Json.mkObj [
    ("uptimeMs", toJson (1 : Nat)), ("workspaces", Json.mkObj [
      ("local:/repo", workspaceStatsEntry.setObjVal! "uptimeMs" (toJson (1 : Nat)))
    ])
  ]
  discard <| expectToolError "global workspace entries reject scoped-only uptime" "invalidResult" <|
    Beam.Output.projectResult .globalStats unexpectedNestedScopeFields
  let activeStats := localStats.setObjVal! "session" <| Json.mkObj [
    ("active", toJson true), ("epoch", toJson (3 : Nat)), ("openDocCount", toJson (2 : Nat))
  ]
  let activeProjected ← expectToolOk "active workspace stats projection" <|
    Beam.Output.projectResult .workspaceStats activeStats
  let activeSession ← requireObjVal "active workspace stats" "session" activeProjected
  requireJsonInt "active session stats" "open_doc_count" 2 activeSession
  discard <| expectToolError "active session stats require epoch" "invalidResult" <|
    Beam.Output.projectResult .workspaceStats <| localStats.setObjVal! "session" <| Json.mkObj [
      ("active", toJson true), ("openDocCount", toJson (2 : Nat))
    ]
  discard <| expectToolError "active session stats require open document count" "invalidResult" <|
    Beam.Output.projectResult .workspaceStats <| localStats.setObjVal! "session" <| Json.mkObj [
      ("active", toJson true), ("epoch", toJson (3 : Nat))
    ]
  discard <| expectToolError "inactive session stats omit epoch and document count" "invalidResult" <|
    Beam.Output.projectResult .workspaceStats <| localStats.setObjVal! "session" <| Json.mkObj [
      ("active", toJson false), ("epoch", toJson (3 : Nat))
    ]
  let localDocs := Json.mkObj [
    ("root", toJson "/repo"),
    ("session", Json.mkObj [("active", toJson false), ("files", Json.arr #[])])
  ]
  let globalDocs := Json.mkObj [("workspaces", Json.mkObj [("local:/repo", localDocs)])]
  discard <| expectToolOk "global open-doc projection" <|
    Beam.Output.projectResult .globalOpenDocs globalDocs
  discard <| expectToolOk "workspace open-doc projection" <|
    Beam.Output.projectResult .workspaceOpenDocs localDocs
  discard <| expectToolError "open-doc scope cannot be inferred from payload" "invalidResult" <|
    Beam.Output.projectResult .workspaceOpenDocs globalDocs

private def checkCrossSurfaceErrorParity : IO Unit := do
  let staleData := Json.mkObj [
    ("reason", toJson "documentVersionMismatch"),
    ("expectedVersion", toJson (3 : Nat)),
    ("acceptedVersion", toJson (4 : Nat))
  ]
  let progress : Beam.Broker.SyncFileProgress := { updates := 2, done := false }
  let errors := #[
    Beam.Broker.errorResponseFor .contentModified "stale document" (some staleData) |>.withFileProgress progress,
    Beam.Broker.errorResponseFor .syncBarrierIncomplete "dependency barrier incomplete"
      (some <| Beam.Broker.staleSyncErrorData "W/B.lean" #[
        { module := "W.A", path := "W/A.lean", needsSave := true }
      ]) |>.withFileProgress progress,
    Beam.Broker.errorResponseFor .requestCancelled "caller cancelled",
    Beam.Broker.errorResponseFor .internalError "explicit null error data" (some Json.null)
  ]
  for response in errors do
    let cliFailure ← match Beam.Cli.prepareOperationResponse (.broker .syncFile) response
        (some "error-parity-request") with
      | .ok _ => throw <| IO.userError "broker error unexpectedly prepared as success"
      | .error error =>
          pure <| Beam.Cli.operationOutputFailure response error (some "error-parity-request")
    let some outputError := cliFailure.publicError?
      | throw <| IO.userError "prepared operation failure lost its public projection"
    let mcpError ← match normalizeBrokerResponse (.leanOperation .sync) response with
      | .ok _ => throw <| IO.userError "MCP broker error unexpectedly projected as success"
      | .error error => pure error
    require "MCP retains shared typed error code" (mcpError.code == outputError.code)
    require "MCP retains shared typed error message" (mcpError.message == outputError.message)
    require "MCP retains shared structured error data" (mcpError.data? == outputError.data?)
    require "MCP retains optional document progress" (mcpError.documentProgress? == outputError.documentProgress?)
    if mcpError.message == "explicit null error data" then
      requireJsonNull "explicit null error data" "data" mcpError.json
    let cliErrorEnvelope := Beam.Cli.prepareFailureResponse cliFailure |>.json
    requireJsonBool "CLI error envelope" "ok" false cliErrorEnvelope
    requireJsonString "CLI error envelope" "client_request_id" "error-parity-request" cliErrorEnvelope
    let cliError ← requireObjVal "CLI error envelope" "error" cliErrorEnvelope
    require "CLI and MCP share error code/message/data/progress presentation"
      (cliError == outputError.json)
    let mcpErrorEnvelope := Beam.Mcp.callToolErrorResult outputError
    requireFieldAbsent "MCP tool error envelope omits duplicate structuredContent" "structuredContent" mcpErrorEnvelope
    requireJsonBool "MCP tool error envelope" "isError" true mcpErrorEnvelope
    let mcpContent ← IO.ofExcept <| mcpErrorEnvelope.getObjValAs? (Array Json) "content"
    require "MCP error has one content block" (mcpContent.size == 1)
    let some mcpErrorText := mcpContent[0]?
      | throw <| IO.userError "MCP error content block missing"
    let text ← IO.ofExcept <| mcpErrorText.getObjValAs? String "text"
    require "MCP error text starts with error code header"
      (text.startsWith s!"error: {outputError.code}\n")

private def sampleSaveResult : Beam.Broker.SaveOleanResult := {
  module := "Demo"
  sourceHash := "source-hash"
  olean := "/tmp/Demo.olean"
  ilean := "/tmp/Demo.ilean"
  c := "/tmp/Demo.c"
  trace := "/tmp/Demo.trace"
  sync := sampleSyncResult
}

private def sampleSaveImportsChangedData : Json :=
  (Beam.Broker.syncResultErrorData sampleSyncResult)
    |>.setObjVal! "path" (toJson sampleSyncResult.path)
    |>.setObjVal! "changedImports" (toJson (#[("Old.Dep" : String), "New.Dep"] : Array String))
    |>.setObjVal! "unresolvedImports" (toJson (#[] : Array String))
    |>.setObjVal! "recoveryPlan"
      (toJson (#[Beam.Broker.RecoveryStep.refresh sampleSyncResult.path] : Array Beam.Broker.RecoveryStep))

private def representativeBrokerFailure
    (code : Beam.Broker.BrokerFailureCode) : Beam.Mcp.ToolName × Beam.Broker.ResponseFailure := Id.run do
  let tool := match code with
    | .invalidParams => .leanOperation .save
    | .requestCancelled => .leanOperation .runAt
    | .contentModified => .leanOperation .sync
    | .workerExited => .leanOperation .sync
    | .syncBarrierIncomplete => .leanOperation .sync
    | .saveTraceStale => .leanOperation .save
    | .saveImportsChanged => .leanOperation .save
    | .saveUnsupportedSetup => .leanOperation .save
    | .saveTargetNotModule => .leanOperation .save
    | .internalError => .leanOperation .runAt
  let data? := match code with
    | .invalidParams => some <| Beam.Broker.syncResultErrorData sampleSyncResult
    | .requestCancelled => none
    | .contentModified => some <| Beam.Broker.documentVersionMismatchErrorData 3 4
        (currentVersion? := some 4) (uri? := some "file:///repo/Demo.lean")
    | .workerExited => some <| Beam.Broker.workerRecoveryData .newBackend
    | .syncBarrierIncomplete => some <| Beam.Broker.staleSyncErrorData "Demo.lean" #[]
    | .saveTraceStale => none
    | .saveImportsChanged => some sampleSaveImportsChangedData
    | .saveUnsupportedSetup => some <| Json.mkObj [
        ("reason", toJson "unsupportedZeroBuildConfiguration"), ("path", toJson "Demo.lean")
      ]
    | .saveTargetNotModule => none
    | .internalError => none
  let failure : Beam.Broker.BrokerFailure := {
    code, message := s!"representative {code.name} producer failure", data?
  }
  return (tool, failure.toResponseFailure)

private def hasUppercaseAscii (value : String) : Bool :=
  value.toList.any fun character => character.toNat >= 65 && character.toNat <= 90

private def isOpaquePublicEvidence (path : Array String) (key : String) : Bool :=
  ["original_data", "observed_response", "operation_response", "helper_error"].contains key ||
    (path == #["operation_outcome"] && key == "error")

private partial def requirePublicSnakeCaseAt
    (label : String) (path : Array String) (json : Json) : IO Unit := do
  match json with
  | .obj fields =>
      for (key, value) in fields.toList do
        if isOpaquePublicEvidence path key then
          continue
        require s!"{label}: public key {String.intercalate "." (path.push key).toList} contains uppercase"
          (!hasUppercaseAscii key)
        requirePublicSnakeCaseAt label (path.push key) value
  | .arr values =>
      for value in values do
        requirePublicSnakeCaseAt label path value
  | _ => pure ()

private def requireProjectionFallback
    (label : String) (data? : Option Json) (raw : Json) : IO Unit := do
  let some data := data? | throw <| IO.userError s!"{label}: expected projected error evidence"
  let original ← requireObjVal label "original_data" data
  require s!"{label}: original error data was changed" (original == raw)
  let projectionError ← IO.ofExcept <| data.getObjValAs? String "projection_error"
  require s!"{label}: projection error is empty" (!projectionError.isEmpty)
  requireFieldAbsent label "sync" data
  let .obj fields := data | throw <| IO.userError s!"{label}: fallback is not an object"
  require s!"{label}: fallback contains unexpected fields" (fields.toList.length == 2)

private def requireOpaqueErrorData
    (label : String) (data? : Option Json) (raw : Json) : IO Unit := do
  let some data := data? | throw <| IO.userError s!"{label}: expected preserved error data"
  let original ← requireObjVal label "original_data" data
  require s!"{label}: original error data was changed" (original == raw)
  requireFieldAbsent label "projection_error" data
  let .obj fields := data | throw <| IO.userError s!"{label}: opaque data wrapper is not an object"
  require s!"{label}: opaque wrapper contains unexpected fields" (fields.toList.length == 1)

private def checkBrokerFailureCodeCompleteness : IO Unit := do
  for code in Beam.Broker.BrokerFailureCode.all do
    let (tool, failure) := representativeBrokerFailure code
    let output ← expectToolError s!"broker failure code {code.name}" code.name <|
      normalizeBrokerResponse tool (.errorResult failure)
    require s!"{code.name}: error message changed" (output.message == failure.error.message)
    require s!"{code.name}: error data presence changed"
      (output.data?.isSome == failure.error.data?.isSome)
    if let some data := output.data? then
      requirePublicSnakeCaseAt s!"{code.name} public error data" #[] data
      match code with
      | .invalidParams =>
          requireFieldAbsent code.name "original_data" data
          discard <| requireObjVal code.name "sync" data
      | .requestCancelled => pure ()
      | .contentModified =>
          requireFieldAbsent code.name "original_data" data
          discard <| requireObjVal code.name "expected_version" data
      | .workerExited =>
          requireFieldAbsent code.name "original_data" data
          discard <| requireObjVal code.name "recovery" data
      | .syncBarrierIncomplete =>
          requireFieldAbsent code.name "original_data" data
          discard <| requireObjVal code.name "target_path" data
      | .saveTraceStale => pure ()
      | .saveImportsChanged =>
          requireFieldAbsent code.name "original_data" data
          discard <| requireObjVal code.name "changed_imports" data
          discard <| requireObjVal code.name "unresolved_imports" data
      | .saveUnsupportedSetup =>
          -- This pre-sync producer reports a simple reason/path pair. Preserve its exact
          -- lower-case public fields instead of classifying its Beam-owned data as opaque.
          requireFieldAbsent code.name "original_data" data
          discard <| requireObjVal code.name "reason" data
          discard <| requireObjVal code.name "path" data
      | .saveTargetNotModule => pure ()
      | .internalError => pure ()

private def checkSaveImportsChangedProjection : IO Unit := do
  let raw := sampleSaveImportsChangedData
  let failure : Beam.Broker.ResponseFailure := {
    error := { code := "saveImportsChanged", message := "imports changed after sync", data? := some raw }
  }
  let output ← expectToolError "save imports changed projection" "saveImportsChanged" <|
    normalizeBrokerResponse (.leanOperation .save) (.errorResult failure)
  let data := output.data?.getD Json.null
  let sync ← requireObjVal "save imports changed" "sync" data
  let expectedSync ← expectToolOk "project expected sync result" <|
    Beam.Output.projectResult (.broker .syncFile) (toJson sampleSyncResult)
  require "save imports changed retains the same public sync shape" (sync == expectedSync)
  requireJsonString "save imports changed" "path" sampleSyncResult.path data
  let changedImports ← IO.ofExcept <| data.getObjValAs? (Array String) "changed_imports"
  require "changed imports are retained" (changedImports == #["Old.Dep", "New.Dep"])
  let unresolvedImports ← IO.ofExcept <| data.getObjValAs? (Array String) "unresolved_imports"
  require "empty unresolved imports are retained" (unresolvedImports.isEmpty)
  let recoveryPlan ← IO.ofExcept <| data.getObjValAs? (Array String) "recovery_plan"
  require "recovery plan is retained" (recoveryPlan == #["lean-beam refresh \"Demo.lean\""])
  requireFieldAbsent "save imports changed" "changedImports" data
  requireFieldAbsent "save imports changed" "unresolvedImports" data
  requireFieldAbsent "save imports changed" "recoveryPlan" data
  requireFieldAbsent "save imports changed" "original_data" data
  requirePublicSnakeCaseAt "save imports changed public data" #[] data

  let malformedRaw := raw.setObjVal! "path" (toJson "Other.lean")
  let malformedFailure : Beam.Broker.ResponseFailure := {
    error := { code := "saveImportsChanged", message := "imports changed", data? := some malformedRaw }
  }
  let malformed ← expectToolError "save imports changed path mismatch" "saveImportsChanged" <|
    normalizeBrokerResponse (.leanOperation .save) (.errorResult malformedFailure)
  requireProjectionFallback "save imports changed path mismatch" malformed.data? malformedRaw

private def checkErrorProjectionFallbacks : IO Unit := do
  let malformedVersion := Json.mkObj [
    ("reason", toJson "documentVersionMismatch"), ("expectedVersion", toJson "three"),
    ("acceptedVersion", toJson (4 : Nat))
  ]
  let malformedVersionError ← expectToolError "malformed typed data fallback" "contentModified" <|
    normalizeBrokerResponse (.leanOperation .sync) <|
      Beam.Broker.errorResponseFor .contentModified "stale" (some malformedVersion)
  requireProjectionFallback "malformed typed data" malformedVersionError.data? malformedVersion

  let extraVersion := Json.mkObj [
    ("reason", toJson "documentVersionMismatch"), ("expectedVersion", toJson (3 : Nat)),
    ("acceptedVersion", toJson (4 : Nat)), ("unexpectedField", toJson true)
  ]
  let extraVersionError ← expectToolError "extra typed data field fallback" "contentModified" <|
    normalizeBrokerResponse (.leanOperation .sync) <|
      Beam.Broker.errorResponseFor .contentModified "stale" (some extraVersion)
  requireProjectionFallback "extra typed data field" extraVersionError.data? extraVersion

  let syncWithExtra := (Beam.Broker.syncResultErrorData sampleSyncResult)
    |>.setObjVal! "hintCount" (toJson (2 : Nat))
  let syncExtraError ← expectToolError "sync error with extra field fallback" "invalidParams" <|
    normalizeBrokerResponse (.leanOperation .save) <|
      Beam.Broker.errorResponseFor .invalidParams "save rejected" (some syncWithExtra)
  requireProjectionFallback "sync error extra field" syncExtraError.data? syncWithExtra

  let unknownBackendData := Json.mkObj [("backendCamel", Json.mkObj [("nestedCamel", toJson true)])]
  let unknownCodeError ← expectToolError "unknown error data fallback" "externalError" <|
    normalizeBrokerResponse (.leanOperation .runAt) <|
      Beam.Broker.Response.errorResult {
        error := { code := "externalError", message := "backend failure", data? := some unknownBackendData }
      }
  requireOpaqueErrorData "unknown backend error data" unknownCodeError.data? unknownBackendData

  let nullError ← expectToolError "explicit null error data" "invalidParams" <|
    normalizeBrokerResponse (.leanOperation .runAt) <|
      Beam.Broker.errorResponseFor .invalidParams "bad params" (some Json.null)
  require "explicit null error data remains null" (nullError.data? == some Json.null)

private def checkControlProjectionCatalog : IO Unit := do
  let command : Beam.CommandInvocation := {
    executable := "lean-beam", arguments := #["--root", "/repo", "recover"]
  }
  let encoded := toJson command
  let malformedCommands := #[
    ("legacy shell string", toJson "lean-beam recover"),
    ("extra field", encoded.setObjVal! "shell" (toJson true)),
    ("empty executable", encoded.setObjVal! "executable" (toJson "")),
    ("invalid arguments", encoded.setObjVal! "arguments" (toJson (#[7] : Array Nat))),
    ("NUL argument", encoded.setObjVal! "arguments"
      (toJson (#[String.singleton (Char.ofNat 0)] : Array String)))
  ]
  for (label, malformed) in malformedCommands do
    let raw := Json.mkObj [("remedyCommand", malformed)]
    let failure : Beam.Broker.ResponseFailure := {
      error := { code := "noLiveSession", message := "no session", data? := some raw }
    }
    requireProjectionFallback s!"command invocation {label}"
      (Beam.Output.OutputError.fromControlFailure failure).data? raw
  let argument := Json.mkObj [
    ("field", toJson "text"), ("preview", toJson "short"), ("omittedChars", toJson (5 : Nat))
  ]
  let operationResponse := Json.mkObj [
    ("result", Json.mkObj [("backendCamel", toJson true)])
  ]
  let catalog : Array (String × Array (String × String)) := #[
    ("invalidParams", #[("argument", "argument")]),
    ("internalError", #[("argument", "argument"),
      ("operationMayHaveCompleted", "operation_may_have_completed"),
      ("operationResponse", "operation_response")]),
    ("setupError", #[("remedyCommand", "remedy_command"),
      ("installationRoot", "installation_root"), ("sessionDir", "session_dir"),
      ("descriptorPath", "descriptor_path"),
      ("selectorPath", "selector_path"), ("selectorText", "selector_text"),
      ("leanCommand", "lean_command"), ("retainedTargets", "retained_targets"),
      ("recoveryPrecondition", "recovery_precondition"),
      ("recordedConfigHash", "recorded_config_hash"),
      ("requestedConfigHash", "requested_config_hash")]),
    ("sessionRecoveryRequired", #[("remedyCommand", "remedy_command"),
      ("sessionDir", "session_dir"), ("descriptorPath", "descriptor_path"),
      ("recoveryPrecondition", "recovery_precondition"),
      ("recordedConfigHash", "recorded_config_hash"),
      ("requestedConfigHash", "requested_config_hash")]),
    ("sessionUnresponsive", #[("remedyCommand", "remedy_command"),
      ("sessionDir", "session_dir"), ("recoveryPrecondition", "recovery_precondition"),
      ("recordedConfigHash", "recorded_config_hash"),
      ("requestedConfigHash", "requested_config_hash")]),
    ("noLiveSession", #[("remedyCommand", "remedy_command"),
      ("sessionDir", "session_dir"), ("recoveryPrecondition", "recovery_precondition"),
      ("recordedConfigHash", "recorded_config_hash"),
      ("requestedConfigHash", "requested_config_hash")]),
    ("sessionShutdownUnconfirmed", #[("remedyCommand", "remedy_command"),
      ("recoveryCommand", "recovery_command"), ("installationRoot", "installation_root"),
      ("sessionDir", "session_dir"), ("recoveryPrecondition", "recovery_precondition")]),
    ("sessionInstallationMismatch", #[("remedyCommand", "remedy_command"),
      ("installationRoot", "installation_root"),
      ("currentInstallationRoot", "current_installation_root"),
      ("sessionDir", "session_dir"), ("recoveryPrecondition", "recovery_precondition")]),
    ("requestCancelled", #[("operationMayHaveCompleted", "operation_may_have_completed"),
      ("operationResponse", "operation_response")]),
    ("brokerUnavailable", #[("operationMayHaveCompleted", "operation_may_have_completed"),
      ("operationResponse", "operation_response")])
  ]
  require "control error data code list has complete fixture coverage"
    (Beam.Output.controlErrorDataCodes == catalog.map Prod.fst)
  let commonFields : Array (String × String) := #[
    ("root", "root"), ("path", "path"), ("generation", "generation"),
    ("detail", "detail"), ("diagnostics", "diagnostics")
  ]
  for (code, specificFields) in catalog do
    let fields := commonFields ++ specificFields
    let rawFields := fields.map fun (key, _) =>
      (key, match key with
        | "argument" => argument
        | "operationMayHaveCompleted" => toJson true
        | "operationResponse" => operationResponse
        | "remedyCommand" | "recoveryCommand" => toJson command
        | "installationRoot" | "currentInstallationRoot" => toJson "/installation"
        | "descriptorPath" => toJson "/session/descriptor.json"
        | "sessionDir" => toJson "/session"
        | "recoveryPrecondition" => toJson "confirm the original worker has stopped"
        | "recordedConfigHash" => toJson "recorded-config"
        | "requestedConfigHash" => toJson "requested-config"
        | "selectorPath" => toJson "/repo/lean-toolchain"
        | "selectorText" => toJson "leanprover/lean4:v4.35.0"
        | "leanCommand" => toJson "/sdk/bin/lean"
        | "retainedTargets" => toJson (#["kept-alias", "leanprover/lean4:v4.34.1"] : Array String)
        | "root" => toJson "/repo"
        | "path" => toJson "Demo.lean"
        | "generation" => toJson "generation-7"
        | "detail" => toJson "control fixture"
        | "diagnostics" => toJson "fixture diagnostics"
        | _ => Json.null)
    let raw := Json.mkObj rawFields.toList
    let failure : Beam.Broker.ResponseFailure := {
      error := { code, message := "catalogued control failure", data? := some raw }
    }
    let prepared := Beam.Cli.prepareControlResponse (.errorResult failure) (some "catalog-request")
    let err ← requireObjVal s!"control catalog {code}" "error" prepared.json
    let actual ← requireObjVal s!"control catalog {code}" "data" err
    let expected := Json.mkObj <| fields.toList.map fun (rawKey, publicKey) =>
      (publicKey, match rawKey with
        | "argument" => Json.mkObj [
            ("field", toJson "text"), ("preview", toJson "short"), ("omitted_chars", toJson (5 : Nat))
          ]
        | "operationResponse" => operationResponse
        | "operationMayHaveCompleted" => toJson true
        | "remedyCommand" | "recoveryCommand" => toJson command
        | "installationRoot" | "currentInstallationRoot" => toJson "/installation"
        | "descriptorPath" => toJson "/session/descriptor.json"
        | "sessionDir" => toJson "/session"
        | "recoveryPrecondition" => toJson "confirm the original worker has stopped"
        | "recordedConfigHash" => toJson "recorded-config"
        | "requestedConfigHash" => toJson "requested-config"
        | "root" => toJson "/repo"
        | "selectorPath" => toJson "/repo/lean-toolchain"
        | "selectorText" => toJson "leanprover/lean4:v4.35.0"
        | "leanCommand" => toJson "/sdk/bin/lean"
        | "retainedTargets" => toJson (#["kept-alias", "leanprover/lean4:v4.34.1"] : Array String)
        | "path" => toJson "Demo.lean"
        | "generation" => toJson "generation-7"
        | "detail" => toJson "control fixture"
        | "diagnostics" => toJson "fixture diagnostics"
        | _ => Json.null)
    require s!"control catalog {code}: output differs from exact public field inventory" (actual == expected)
    requirePublicSnakeCaseAt s!"control catalog {code}" #[] actual

  let doctorLines := toJson (#["project root: /repo", "daemon status: recovery required"] : Array String)
  let doctorFailure : Beam.Broker.ResponseFailure := {
    error := { code := "sessionRecoveryRequired", message := "doctor recovery", data? := some <|
      Json.mkObj [("diagnostics", doctorLines), ("remedyCommand", toJson command)] }
  }
  let doctorData := (Beam.Output.OutputError.fromControlFailure doctorFailure).data?.getD Json.null
  require "doctor diagnostic lines remain structured" ((← requireObjVal "doctor" "diagnostics" doctorData) == doctorLines)
  requireFieldAbsent "doctor diagnostics" "projection_error" doctorData
  let invalidDoctorData := Json.mkObj [("diagnostics", Json.arr #[toJson (1 : Nat)])]
  let invalidDoctor := { doctorFailure with
    error := { doctorFailure.error with data? := some invalidDoctorData } }
  requireProjectionFallback "invalid doctor diagnostic line"
    (Beam.Output.OutputError.fromControlFailure invalidDoctor).data?
    (invalidDoctor.error.data?.getD Json.null)

  let malformedArgument := Json.mkObj [
    ("field", toJson "text"), ("preview", toJson "short"), ("omittedChars", toJson (5 : Nat)),
    ("backendExtra", toJson true)
  ]
  let malformedRaw := Json.mkObj [("argument", malformedArgument)]
  let malformedFailure : Beam.Broker.ResponseFailure := {
    error := { code := "invalidParams", message := "invalid input", data? := some malformedRaw }
  }
  let malformed := Beam.Output.OutputError.fromControlFailure malformedFailure
  requireProjectionFallback "control argument extra field" malformed.data? malformedRaw

  let unknownControlRaw := Json.mkObj [
    ("remedyCommand", toJson command),
    ("backendFieldCamel", Json.mkObj [("nestedCamel", toJson true)])
  ]
  let unknownControlFailure : Beam.Broker.ResponseFailure := {
    error := { code := "noLiveSession", message := "no session", data? := some unknownControlRaw }
  }
  let unknownControl := Beam.Output.OutputError.fromControlFailure unknownControlFailure
  requireProjectionFallback "unknown field for recognized control code" unknownControl.data? unknownControlRaw

  let unknownCodeFailure : Beam.Broker.ResponseFailure := {
    error := { code := "externalError", message := "backend failure", data? := some unknownControlRaw }
  }
  let unknownCode := Beam.Output.OutputError.fromControlFailure unknownCodeFailure
  requireOpaqueErrorData "unknown control code" unknownCode.data? unknownControlRaw

private def checkTypedErrorDataProjection : IO Unit := do
  let versionData := Beam.Broker.documentVersionMismatchErrorData 3 4
    (currentVersion? := some 4) (uri? := some "file:///repo/Demo.lean")
  let versionError ← expectToolError "version mismatch projection" "contentModified" <|
    normalizeBrokerResponse (.leanOperation .sync) <|
      Beam.Broker.errorResponseFor .contentModified "stale" (some versionData)
  let versionProjected := versionError.data?.getD Json.null
  requirePublicSnakeCaseAt "version mismatch" #[] versionProjected
  requireJsonInt "version mismatch" "expected_version" 3 versionProjected
  requireJsonInt "version mismatch" "accepted_version" 4 versionProjected
  requireJsonInt "version mismatch" "current_version" 4 versionProjected
  requireFieldAbsent "version mismatch" "expectedVersion" versionProjected

  let changedData := Json.mkObj [
    ("reason", toJson "documentChanged"), ("uri", toJson "file:///repo/Demo.lean")
  ]
  let changedError ← expectToolError "document changed projection" "contentModified" <|
    normalizeBrokerResponse (.leanOperation .runAt) <|
      Beam.Broker.errorResponseFor .contentModified "changed" (some changedData)
  let changed ← IO.ofExcept <| (changedError.data?.getD Json.null).getObjVal? "reason"
  require "document changed without version stays projectable" (changed == toJson "documentChanged")
  requirePublicSnakeCaseAt "document changed" #[] (changedError.data?.getD Json.null)

  let hashData := Json.mkObj [
    ("expectedHash", toJson (11 : Nat)), ("actualHash", toJson (12 : Nat)),
    ("uri", toJson "file:///repo/Demo.lean")
  ]
  let hashError ← expectToolError "hash mismatch projection" "contentModified" <|
    normalizeBrokerResponse (.leanOperation .save) <|
      Beam.Broker.errorResponseFor .contentModified "hash changed" (some hashData)
  let hashProjected := hashError.data?.getD Json.null
  requirePublicSnakeCaseAt "hash mismatch" #[] hashProjected
  requireJsonInt "hash mismatch" "expected_hash" 11 hashProjected
  requireJsonInt "hash mismatch" "actual_hash" 12 hashProjected
  requireFieldAbsent "hash mismatch" "expectedHash" hashProjected

  let hints := #[
    ({ module := "Dep", path := "Dep.lean", needsSave := true } : Beam.Broker.StaleDirectDepHint),
    ({ module := "Other", path := "Other.lean", needsSave := false } : Beam.Broker.StaleDirectDepHint)
  ]
  let staleData := Beam.Broker.staleSyncErrorData "Demo.lean" hints
  let staleError ← expectToolError "stale dependency projection" "syncBarrierIncomplete" <|
    normalizeBrokerResponse (.leanOperation .sync) <|
      Beam.Broker.errorResponseFor .syncBarrierIncomplete "barrier incomplete" (some staleData)
  let staleProjected := staleError.data?.getD Json.null
  requirePublicSnakeCaseAt "stale dependency" #[] staleProjected
  requireJsonString "stale dependency data" "target_path" "Demo.lean" staleProjected
  let staleHints ← IO.ofExcept <| staleProjected.getObjValAs? (Array Json) "stale_direct_deps"
  let some firstHint := staleHints[0]? | throw <| IO.userError "stale dependency hint missing"
  requireJsonBool "stale dependency hint" "needs_save" true firstHint
  let plan ← IO.ofExcept <| staleProjected.getObjValAs? (Array String) "recovery_plan"
  require "recovery plan preserves the broker's copyable commands"
    (plan == #["lean-beam save \"Dep.lean\"", "lean-beam refresh \"Demo.lean\""])
  require "normal stale-dependency recovery does not request an external build"
    (!plan.any (·.contains "lake build"))

  let noStaleDeps := Beam.Broker.staleSyncErrorData "Demo.lean" #[
    { module := "Saved", path := "Saved.lean", needsSave := false }
  ]
  let noStaleError ← expectToolError "saved dependency projection" "syncBarrierIncomplete" <|
    normalizeBrokerResponse (.leanOperation .sync) <|
      Beam.Broker.errorResponseFor .syncBarrierIncomplete "barrier incomplete" (some noStaleDeps)
  let noStaleProjected := noStaleError.data?.getD Json.null
  let noStalePlan ← IO.ofExcept <| noStaleProjected.getObjValAs? (Array String) "recovery_plan"
  require "already-saved dependency recovery only refreshes the target"
    (noStalePlan == #["lean-beam refresh \"Demo.lean\""])

  let successfulSync ← expectToolOk "successful sync for error-data comparison" <|
    Beam.Output.projectResult (.broker .syncFile) (toJson sampleSyncResult)
  let syncErrorData := Beam.Broker.syncResultErrorData sampleSyncResult
  let invalidParamsSyncError ← expectToolError "invalidParams sync error projection" "invalidParams" <|
    normalizeBrokerResponse (.leanOperation .save) <|
      Beam.Broker.errorResponseFor .invalidParams "save rejected" (some syncErrorData)
  let invalidParamsData := invalidParamsSyncError.data?.getD Json.null
  requirePublicSnakeCaseAt "invalidParams embedded sync" #[] invalidParamsData
  let invalidParamsSync ← IO.ofExcept <| invalidParamsData.getObjVal? "sync"
  require "save rejection embedded sync matches the successful sync projection"
    (invalidParamsSync == successfulSync)

  let batchOnlyReason := "Lake module uses batch-only moreLeanArgs"
  let batchOnlyData := syncErrorData
    |>.setObjVal! "reason" (toJson batchOnlyReason)
    |>.setObjVal! "path" (toJson sampleSyncResult.path)
  let batchOnlyError ← expectToolError "batch-only setup with sync receipt" "saveUnsupportedSetup" <|
    normalizeBrokerResponse (.leanOperation .save) <|
      Beam.Broker.errorResponseFor .saveUnsupportedSetup "unsupported save" (some batchOnlyData)
  let batchOnlyPublic := batchOnlyError.data?.getD Json.null
  let batchOnlySync ← requireObjVal "batch-only setup" "sync" batchOnlyPublic
  require "batch-only embedded sync matches the successful public projection" (batchOnlySync == successfulSync)
  requireJsonString "batch-only setup" "reason" batchOnlyReason batchOnlyPublic
  requireJsonString "batch-only setup" "path" sampleSyncResult.path batchOnlyPublic
  requireFieldAbsent "batch-only setup" "projection_error" batchOnlyPublic
  requirePublicSnakeCaseAt "batch-only setup" #[] batchOnlyPublic

  let deferredSyncErrorData := syncErrorData
    |>.setObjVal! "reason" (toJson Beam.LSP.Save.saveReadinessDeferredCompilationReason)
    |>.setObjVal! "path" (toJson sampleSyncResult.path)
  let syncError ← expectToolError "embedded sync error projection" "saveUnsupportedSetup" <|
    normalizeBrokerResponse (.leanOperation .save) <|
      Beam.Broker.errorResponseFor .saveUnsupportedSetup "unsupported save" (some deferredSyncErrorData)
  let projectedSync ← IO.ofExcept <| (syncError.data?.getD Json.null).getObjVal? "sync"
  requirePublicSnakeCaseAt "deferred compilation sync" #[] (syncError.data?.getD Json.null)
  require "deferred-save embedded sync matches the successful sync projection"
    (projectedSync == successfulSync)

  let saveData := Json.mkObj [
    ("saved", toJson sampleSaveResult),
    ("originalData", Json.mkObj [("backendCamel", toJson true)])
  ]
  let saveFailure : Beam.Broker.ResponseFailure := {
    error := { code := "rpcNeedsReconnect", message := "close notification failed", data? := some saveData }
  }
  let saveError ← expectToolError "committed save error projection" "rpcNeedsReconnect" <|
    Beam.Output.projectResponse .closeSave (.errorResult saveFailure)
  let saveErrorData := saveError.data?.getD Json.null
  requirePublicSnakeCaseAt "committed save failure" #[] saveErrorData
  let saved ← IO.ofExcept <| saveErrorData.getObjVal? "saved"
  requireJsonString "committed save" "source_hash" "source-hash" saved
  discard <| requireObjVal "committed save" "sync" saved
  let original ← requireObjVal "committed save error" "original_data" saveErrorData
  requireJsonBool "opaque original data" "backendCamel" true original

  let workerData := Beam.Broker.workerRecoveryData (.sync "file:///repo/Demo.lean")
    (some <| Json.mkObj [("untrustedCamel", toJson "preserved")])
  let workerFailure : Beam.Broker.ResponseFailure := {
    error := { code := "workerCrashed", message := "worker exited", data? := some workerData }
  }
  let workerError ← expectToolError "worker recovery projection" "workerCrashed" <|
    normalizeBrokerResponse (.leanOperation .sync) (.errorResult workerFailure)
  let workerProjected := workerError.data?.getD Json.null
  requirePublicSnakeCaseAt "worker recovery" #[] workerProjected
  let recovery ← requireObjVal "worker recovery" "recovery" workerProjected
  requireJsonString "worker recovery" "kind" "sync" recovery
  requireJsonString "worker recovery" "uri" "file:///repo/Demo.lean" recovery
  let original ← requireObjVal "worker recovery" "original_data" workerProjected
  requireJsonString "worker original data" "untrustedCamel" "preserved" original

  let operationResponse := Beam.Broker.Response.success <| Json.mkObj [("producerCamel", toJson true)]
  let helperErrorValue : Beam.Broker.Error := {
    code := "internalError"
    message := "helper operation failed"
    data? := some <| Json.mkObj [("backendCamel", toJson "opaque")]
  }
  let cleanupData := Json.mkObj [
    ("reason", toJson "helperCleanupFailed"),
    ("operation", toJson "save"),
    ("operationOutcome", Json.mkObj [
      ("status", toJson "failed"), ("error", toJson helperErrorValue)
    ]),
    ("cleanup", Json.mkObj [("processJob", toJson "process did not exit")]),
    ("operationResponse", toJson operationResponse)
  ]
  let cleanupError ← expectToolError "helper cleanup failure projection" "internalError" <|
    normalizeBrokerResponse (.leanOperation .save) <|
      Beam.Broker.errorResponseFor .internalError "cleanup failed" (some cleanupData)
  let cleanupProjected := cleanupError.data?.getD Json.null
  requirePublicSnakeCaseAt "helper cleanup" #[] cleanupProjected
  let outcome ← requireObjVal "helper cleanup error" "operation_outcome" cleanupProjected
  let nestedError ← requireObjVal "helper operation outcome" "error" outcome
  require "nested helper error remains opaque typed evidence" (nestedError == toJson helperErrorValue)
  let rawResponse ← requireObjVal "helper cleanup error" "operation_response" cleanupProjected
  require "operation response evidence is preserved" (rawResponse == toJson operationResponse)
  let cleanup ← requireObjVal "helper cleanup error" "cleanup" cleanupProjected
  requireJsonString "helper cleanup" "process_job" "process did not exit" cleanup

  let helperWrapper := Json.mkObj [("helperError", toJson helperErrorValue)]
  let helperWrapperError ← expectToolError "helper error wrapper projection" "internalError" <|
    normalizeBrokerResponse (.leanOperation .save) <|
      Beam.Broker.errorResponseFor .internalError "helper failed" (some helperWrapper)
  let helperProjected := helperWrapperError.data?.getD Json.null
  requirePublicSnakeCaseAt "helper wrapper" #[] helperProjected
  let helperDetail ← requireObjVal "helper error wrapper" "helper_error" helperProjected
  require "helper error remains opaque typed evidence" (helperDetail == toJson helperErrorValue)

  let malformedData := Json.mkObj [
    ("reason", toJson "documentVersionMismatch"), ("expectedVersion", toJson "three"),
    ("acceptedVersion", toJson (4 : Nat)), ("backendCamel", toJson "keep")
  ]
  let malformedError ← expectToolError "malformed known error data remains evidence" "contentModified" <|
    normalizeBrokerResponse (.leanOperation .sync) <|
      Beam.Broker.errorResponseFor .contentModified "stale" (some malformedData)
  requireProjectionFallback "malformed known error data" malformedError.data? malformedData
  let opaqueData := Json.mkObj [("backendCamel", Json.mkObj [("nestedCamel", toJson true)])]
  let opaqueError ← expectToolError "unknown backend error data remains opaque" "internalError" <|
    normalizeBrokerResponse (.leanOperation .runAt) <|
      Beam.Broker.errorResponseFor .internalError "backend failure" (some opaqueData)
  requireOpaqueErrorData "unknown nested backend JSON" opaqueError.data? opaqueData

  let externalData := Beam.Broker.syncResultErrorData sampleSyncResult
  let externalFailure : Beam.Broker.ResponseFailure := {
    error := { code := "externalError", message := "backend-defined error", data? := some externalData }
  }
  let externalError ← expectToolError "unknown error code does not infer a sync wrapper" "externalError" <|
    normalizeBrokerResponse (.leanOperation .save) (.errorResult externalFailure)
  requireOpaqueErrorData "unknown code preserves sync-shaped backend data"
    externalError.data? externalData
  let externalControlFailure : Beam.Broker.ResponseFailure := {
    error := { code := "externalError", message := "backend-defined error", data? := some <|
      Json.mkObj [("argument", Json.mkObj [
        ("field", toJson "text"), ("preview", toJson "short"), ("omittedChars", toJson (5 : Nat))
      ])] }
  }
  let externalControl := Beam.Output.OutputError.fromControlFailure externalControlFailure
  requireOpaqueErrorData "control projection does not rename unknown error data"
    externalControl.data? (externalControlFailure.error.data?.getD Json.null)

  let controlData := Json.mkObj [
    ("argument", Json.mkObj [
      ("field", toJson "text"), ("preview", toJson "short"), ("omittedChars", toJson (5 : Nat))
    ])
  ]
  let controlFailure : Beam.Broker.ResponseFailure := {
    error := { code := "invalidParams", message := "invalid input", data? := some controlData }
  }
  let controlError := Beam.Output.OutputError.fromControlFailure controlFailure
  let controlProjected := controlError.data?.getD Json.null
  let argument ← requireObjVal "control error" "argument" controlProjected
  requireJsonInt "control argument preview" "omitted_chars" 5 argument
  requireFieldAbsent "control argument preview" "omittedChars" argument
  requirePublicSnakeCaseAt "control argument projection" #[] controlProjected

  let recoveryControlFailure : Beam.Broker.ResponseFailure := {
    error := { code := "sessionRecoveryRequired", message := "recover session", data? := some <|
      Json.mkObj [
        ("remedyCommand", toJson ({ executable := "lean-beam", arguments := #["status"] } : Beam.CommandInvocation)),
        ("sessionDir", toJson "/tmp/beam-session"),
        ("recoveryPrecondition", toJson "verify owner stopped")
      ] }
  }
  let recoveryControl := Beam.Output.OutputError.fromControlFailure recoveryControlFailure
  let recoveryControlData := recoveryControl.data?.getD Json.null
  require "control remedy retains invocation"
    ((recoveryControlData.getObjValAs? Beam.CommandInvocation "remedy_command").toOption ==
      some { executable := "lean-beam", arguments := #["status"] })
  requireJsonString "control error" "session_dir" "/tmp/beam-session" recoveryControlData
  requireJsonString "control error" "recovery_precondition" "verify owner stopped" recoveryControlData

  -- Session-control metadata is public recovery data, including conditional commands. Keep
  -- exact command text and opaque details; only the owning error code permits each rename.
  let sessionCases : Array (String × Array (String × String)) := #[
    ("sessionShutdownUnconfirmed", #[("remedyCommand", "remedy_command"),
      ("recoveryCommand", "recovery_command"), ("installationRoot", "installation_root"),
      ("sessionDir", "session_dir"), ("recoveryPrecondition", "recovery_precondition")]),
    ("sessionInstallationMismatch", #[("remedyCommand", "remedy_command"),
      ("installationRoot", "installation_root"), ("currentInstallationRoot", "current_installation_root"),
      ("sessionDir", "session_dir"), ("recoveryPrecondition", "recovery_precondition")]),
    ("setupError", #[("remedyCommand", "remedy_command"), ("installationRoot", "installation_root"),
      ("sessionDir", "session_dir"), ("recoveryPrecondition", "recovery_precondition"),
      ("recordedConfigHash", "recorded_config_hash"), ("requestedConfigHash", "requested_config_hash")]),
    ("sessionRecoveryRequired", #[("remedyCommand", "remedy_command"),
      ("recoveryPrecondition", "recovery_precondition")])
  ]
  let command : Beam.CommandInvocation := {
    executable := "/owning installation/bin/lean-beam"
    arguments := #["--root", "/project", "recover", "--generation", "generation-7"]
  }
  let unchanged := [("generation", toJson "generation-7"), ("root", toJson "/project"),
    ("detail", toJson "owner state is unconfirmed"), ("diagnostics", toJson "probe output")]
  for (code, fields) in sessionCases do
    let fieldValue := fun (key : String) => match key with
      | "remedyCommand" => if code == "sessionShutdownUnconfirmed" then
          toJson { command with arguments := #["--root", "/project", "status"] } else toJson command
      | "recoveryCommand" => toJson command
      | "installationRoot" => toJson "/owning installation"
      | "currentInstallationRoot" => toJson "/current installation"
      | "sessionDir" => toJson "/session directory"
      | "recoveryPrecondition" => toJson "independently verify all original producers have stopped"
      | "recordedConfigHash" => toJson "recorded-config"
      | "requestedConfigHash" => toJson "requested-config"
      | _ => toJson "unexpected fixture field"
    let data := Json.mkObj <| fields.toList.map (fun (raw, _) => (raw, fieldValue raw)) ++ unchanged
    let failure : Beam.Broker.ResponseFailure := {
      error := { code, message := "session control failed", data? := some data }
    }
    let response := Beam.Cli.prepareControlResponse (.errorResult failure) (some "session-request")
    let error ← requireObjVal "session-control envelope" "error" response.json
    let actual ← requireObjVal "session-control error" "data" error
    let expected := Json.mkObj <| fields.toList.map (fun (raw, publicKey) => (publicKey, fieldValue raw)) ++ unchanged
    require "session-control fields use only public spellings" (actual == expected)
    require "session-control preparation retains original evidence" (toJson response.observed == toJson (Beam.Broker.Response.errorResult failure))
    requireJsonString "session-control correlation" "client_request_id" "session-request" response.json
    let malformed := data.setObjVal! "remedyCommand" (toJson (7 : Nat))
    let malformedFailure := { failure with error := { failure.error with data? := some malformed } }
    requireProjectionFallback "malformed session metadata"
      (Beam.Output.OutputError.fromControlFailure malformedFailure).data? malformed
  let noConditionalRecovery : Beam.Broker.ResponseFailure := {
    error := { code := "sessionShutdownUnconfirmed", message := "check status", data? := some <|
      Json.mkObj [("remedyCommand", toJson ({ executable := "lean-beam", arguments := #["status"] } : Beam.CommandInvocation))] }
  }
  let noConditionalData := (Beam.Output.OutputError.fromControlFailure noConditionalRecovery).data?.getD Json.null
  requireFieldAbsent "no conditional recovery supplied" "recovery_command" noConditionalData
  require "status remedy without recovery"
    ((noConditionalData.getObjValAs? Beam.CommandInvocation "remedy_command").toOption ==
      some { executable := "lean-beam", arguments := #["status"] })
  let unrelatedRecovery : Beam.Broker.ResponseFailure := {
    error := { code := "externalError", message := "opaque backend", data? := some <|
      Json.mkObj [("recoveryCommand", toJson command), ("installationRoot", toJson "/opaque")] }
  }
  requireOpaqueErrorData "unknown codes retain recovery-shaped opaque data"
    (Beam.Output.OutputError.fromControlFailure unrelatedRecovery).data?
    (unrelatedRecovery.error.data?.getD Json.null)

  let uncertainControlFailure : Beam.Broker.ResponseFailure := {
    error := { code := "brokerUnavailable", message := "delivery uncertain", data? := some <|
      Json.mkObj [
        ("operationMayHaveCompleted", toJson true),
        ("operationResponse", toJson operationResponse)
      ] }
  }
  let uncertainControl := Beam.Output.OutputError.fromControlFailure uncertainControlFailure
  let uncertainControlData := uncertainControl.data?.getD Json.null
  requireJsonBool "control error" "operation_may_have_completed" true uncertainControlData
  let operationReceipt ← requireObjVal "control error" "operation_response" uncertainControlData
  require "control operation response remains opaque" (operationReceipt == toJson operationResponse)

  let deliveryFailure := Beam.Broker.responseFailureFor .internalError "output frame rejected"
    (some <| toJson ({} : Beam.Broker.UnconfirmedOperationData))
  let preparedDelivery := Beam.Cli.prepareControlResponse deliveryFailure.toResponse (some "delivery-failure")
  let cliDeliveryError ← requireObjVal "delivery failure CLI" "error" preparedDelivery.json
  let cliDeliveryData ← requireObjVal "delivery failure CLI" "data" cliDeliveryError
  requireJsonBool "delivery failure CLI" "operation_may_have_completed" true cliDeliveryData
  let mcpDeliveryError ← expectToolError "delivery failure MCP" "internalError" <|
    normalizeBrokerResponse (.leanOperation .runAt) deliveryFailure.toResponse
  requireJsonBool "delivery failure MCP" "operation_may_have_completed" true
    (mcpDeliveryError.data?.getD Json.null)
  for malformed in #[
      (toJson ({} : Beam.Broker.UnconfirmedOperationData)).setObjVal! "operationMayHaveCompleted" (toJson "true"),
      (toJson ({} : Beam.Broker.UnconfirmedOperationData)).setObjVal! "unexpected" (toJson true)
    ] do
    let failure := { deliveryFailure with error := { deliveryFailure.error with data? := some malformed } }
    let error ← expectToolError "malformed delivery outcome" "internalError" <|
      normalizeBrokerResponse (.leanOperation .runAt) failure.toResponse
    requireProjectionFallback "malformed delivery outcome" error.data? malformed

  let malformedControl := controlData.setObjVal! "argument" <| Json.mkObj [
    ("field", toJson "text"), ("preview", toJson "short"), ("omittedChars", toJson "five")
  ]
  let malformedControlFailure : Beam.Broker.ResponseFailure := {
    error := { code := "invalidParams", message := "invalid input", data? := some malformedControl }
  }
  let malformedControlError := Beam.Output.OutputError.fromControlFailure malformedControlFailure
  requireProjectionFallback "malformed control metadata" malformedControlError.data? malformedControl


private def checkSyncAndSaveNormalization : IO Unit := do
  let normalizedSync ← expectToolOk "normalize sync result" <|
    normalizeBrokerResponse (.leanOperation .sync) <|
      (Beam.Broker.Response.success <| toJson sampleSyncResult).withFileProgress {
        updates := 4
        done := false
        rangeStartLine? := some 1
        rangeEndLine? := some 20
      }
  requireJsonString "sync result" "path" "Demo.lean" normalizedSync
  requireJsonInt "sync result" "version" 7 normalizedSync
  let diagnostics ← requireObjVal "sync result" "diagnostics" normalizedSync
  let counts ← requireObjVal "sync diagnostics" "counts" diagnostics
  requireJsonInt "sync diagnostic counts" "error" 1 counts
  requireFieldAbsent "sync diagnostic counts omits zero information" "information" counts
  let items ← IO.ofExcept <| diagnostics.getObjValAs? (Array Json) "items"
  let some item := items[0]?
    | throw <| IO.userError "sync diagnostic items should contain the warning"
  requireJsonString "sync diagnostic item" "severity" "warning" item
  requireFieldAbsent "sync diagnostic item omits false completion_blocking" "completion_blocking" item
  requireFieldAbsent "sync diagnostic item omits redundant uri" "uri" item
  requireFieldAbsent "sync diagnostic item" "completionBlocking" item
  let readiness ← requireObjVal "sync result" "readiness" normalizedSync
  requireJsonBool "sync readiness" "save_ready" false readiness
  requireJsonString "sync readiness" "reason" "documentErrors" readiness
  requireJsonInt "sync readiness" "blocking_error_count" 1 readiness
  discard <| requireObjVal "sync readiness" "blocking_messages" readiness
  let progress ← requireObjVal "sync result" "document_progress" normalizedSync
  requireJsonBool "sync document progress" "done" false progress
  requireJsonInt "sync document progress" "range_start_line" 1 progress
  requireJsonInt "sync document progress" "range_end_line" 20 progress
  requireFieldAbsent "sync result" "file_progress" normalizedSync
  requireFieldAbsent "sync result" "syncSummary" normalizedSync

  let dupRange : Lean.Lsp.Range := { start := { line := 3, character := 0 }, «end» := { line := 3, character := 5 } }
  let dedupSyncResult : Beam.Broker.SyncFileResult := {
    path := "Demo.lean"
    version := 8
    diagnostics := {
      counts := { error := 1, warning := 1 }
      items? := some #[
        { path := "Demo.lean", uri := "file:///repo/Demo.lean", severity? := some .error,
          range := dupRange, message := "type mismatch" },
        { path := "Demo.lean", uri := "file:///repo/Demo.lean", severity? := some .warning,
          range := { start := { line := 5, character := 0 }, «end» := { line := 5, character := 2 } },
          message := "unused variable" }
      ]
    }
    readiness := {
      saveReady := false
      reason := "documentErrors"
      blockingErrorCount := 1
      blockingDiagnostics := #[{ range := dupRange, severity? := some .error, message := "type mismatch" }]
    }
  }
  let dedupSync ← expectToolOk "sync deduplicates blocking diagnostics from items" <|
    normalizeBrokerResponse (.leanOperation .sync) (Beam.Broker.Response.success <| toJson dedupSyncResult)
  let dedupDiag ← requireObjVal "dedup sync" "diagnostics" dedupSync
  let dedupItems ← IO.ofExcept <| dedupDiag.getObjValAs? (Array Json) "items"
  require "sync items omits duplicate already in blocking_diagnostics" (dedupItems.size == 1)
  requireJsonString "sync items keeps non-duplicate warning" "message" "unused variable" dedupItems[0]!

  let hoverProjected ← expectToolOk "hover flattens MarkupContent" <|
    normalizeBrokerResponse (.leanOperation .hover) <|
      Beam.Broker.Response.success <| Json.mkObj [
        ("contents", Json.mkObj [("kind", toJson "markdown"), ("value", toJson "```lean\nNat\n```")])
      ]
  requireJsonString "hover flattened contents" "contents" "```lean\nNat\n```" hoverProjected

  let defProjected ← expectToolOk "definition normalizes file:// URI to workspace-relative path" <|
    normalizeBrokerResponse (.leanOperation .definition)
      (Beam.Broker.Response.success <| Json.arr #[
        Json.mkObj [
          ("uri", toJson "file:///repo/Sub/Foo.lean"),
          ("range", toJson dupRange)
        ]
      ])
      (some (System.FilePath.mk "/repo"))
  let defLocs ← IO.ofExcept <| defProjected.getObjValAs? (Array Json) "locations"
  require "definition returns normalized location array" (defLocs.size == 1)
  requireJsonString "definition normalizes path" "path" "Sub/Foo.lean" defLocs[0]!

  let rawSave := Json.mkObj [
    ("path", toJson "Demo.lean"),
    ("module", toJson "Demo"),
    ("version", toJson (7 : Nat)),
    ("sourceHash", toJson "abc"),
    ("olean", toJson "/tmp/Demo.olean"),
    ("ilean", toJson "/tmp/Demo.ilean"),
    ("c", toJson "/tmp/Demo.c"),
    ("trace", toJson "/tmp/Demo.olean.trace"),
    ("oleanServer", toJson "/tmp/Demo.olean.server"),
    ("irSig", toJson "/tmp/Demo.ir.sig"),
    ("sync", toJson sampleSyncResult)
  ]
  let normalizedSave ← expectToolOk "normalize save result" <|
    normalizeBrokerResponse (.leanOperation .save) <|
      (Beam.Broker.Response.success rawSave).withFileProgress { updates := 4, done := true }
  requireJsonString "save result" "source_hash" "abc" normalizedSave
  requireJsonString "save result" "olean_server" "/tmp/Demo.olean.server" normalizedSave
  requireJsonString "save result" "ir_sig" "/tmp/Demo.ir.sig" normalizedSave
  requireFieldAbsent "save result" "irSig" normalizedSave
  requireFieldAbsent "save result" "sourceHash" normalizedSave
  let saveSync ← requireObjVal "save result" "sync" normalizedSave
  discard <| requireObjVal "save sync result" "readiness" saveSync
  requireFieldAbsent "save result omits done document_progress" "document_progress" normalizedSave

  let normalizedCloseSave ← expectToolOk "normalize close-save result" <|
    Beam.Output.projectResponse .closeSave <| Beam.Broker.Response.success <|
      Json.mkObj [
        ("closed", toJson true),
        ("saved", rawSave)
      ]
  requireJsonBool "close-save result" "closed" true normalizedCloseSave
  let saved ← requireObjVal "close-save result" "saved" normalizedCloseSave
  discard <| requireObjVal "close-save saved result" "sync" saved

  let savedCheckpoint ← expectOk "typed committed checkpoint" <|
    fromJson? (α := Beam.Broker.SaveOleanResult) rawSave
  let staleData := toJson ({ saved := savedCheckpoint, currentVersion? := some 7 } :
    Beam.Broker.SaveFinalizationStaleData)
  let stale ← expectToolError "normalize committed stale close" "contentModified" <|
    Beam.Output.projectResponse .closeSave <|
      Beam.Broker.errorResponseFor .contentModified "document reopened" (some staleData)
  let staleDataProjected := stale.data?.getD Json.null
  let staleSaved ← requireObjVal "stale close" "saved" staleDataProjected
  requireJsonString "stale close saved receipt" "source_hash" "abc" staleSaved
  requireJsonInt "stale close" "current_version" 7 staleDataProjected
  requireFieldAbsent "stale close" "currentVersion" staleDataProjected

  discard <| expectToolError "save result with undeclared field" "invalidResult" <|
    normalizeBrokerResponse (.leanOperation .save) <| Beam.Broker.Response.success <|
      rawSave.setObjVal! "extra" (toJson true)
  discard <| expectToolError "close-save result with undeclared field" "invalidResult" <|
    Beam.Output.projectResponse .closeSave <| Beam.Broker.Response.success <|
      Json.mkObj [
        ("closed", toJson true),
        ("saved", rawSave),
        ("extra", toJson true)
      ]

private def checkTransportErrorNormalization : IO Unit := do
  let err ← expectToolError "normalize transport error" "invalidParams" <|
    normalizeBrokerResponse (.leanOperation .runAt) <|
      Beam.Broker.errorResponseFor .invalidParams "bad position"
  require "transport error message" (err.message == "bad position")

private def checkTodoNormalization : IO Unit := do
  let rawTodo := Json.mkObj [
    ("uri", toJson ("file:///repo/Demo.lean" : String)),
    ("version", toJson (1 : Nat)),
    ("range", toJson ({ start := { line := 0, character := 0 }, «end» := { line := 2, character := 0 } } : Lean.Lsp.Range)),
    ("items", Json.arr #[
      Json.mkObj [
        ("kind", toJson Beam.LSP.Todo.TodoKind.incompleteProof),
        ("range", toJson ({ start := { line := 1, character := 2 }, «end» := { line := 1, character := 7 } } : Lean.Lsp.Range)),
        ("runAtPosition", toJson ({ line := 1, character := 7 } : Lean.Lsp.Position)),
        ("proofState", toJson ({ goals := #[] } : Beam.LSP.Lib.ProofState))
      ],
      Json.mkObj [
        ("kind", toJson Beam.LSP.Todo.TodoKind.codeAction),
        ("range", toJson ({ start := { line := 1, character := 10 }, «end» := { line := 1, character := 11 } } : Lean.Lsp.Range)),
        ("runAtPosition", toJson ({ line := 1, character := 10 } : Lean.Lsp.Position)),
        ("codeAction", Json.mkObj [
          ("title", toJson ("Replace fixture hole with zero" : String)),
          ("kind", toJson ("quickfix" : String))
        ])
      ],
      -- Goals that no source position selects, such as those left after a branch bullet.
      Json.mkObj [
        ("kind", toJson Beam.LSP.Todo.TodoKind.incompleteProof),
        ("range", toJson ({ start := { line := 2, character := 4 }, «end» := { line := 2, character := 9 } } : Lean.Lsp.Range)),
        ("proofState", toJson ({ goals := #[] } : Beam.LSP.Lib.ProofState))
      ]
    ])
  ]
  let normalized ← expectToolOk "normalize todo result" <|
    normalizeBrokerResponse (.leanOperation .todo)
      (Beam.Broker.Response.success rawTodo)
  let items ← requireObjVal "todo result" "items" normalized
  let item ←
    match items with
    | Json.arr items =>
        match items[0]? with
        | some item => pure item
        | none => throw <| IO.userError "todo result: expected first item"
    | _ => throw <| IO.userError s!"todo result: expected items array, got {items.compress}"
  discard <| requireObjVal "todo item" "run_at_position" item
  discard <| requireObjVal "todo item" "proof_state" item
  requireFieldAbsent "todo item" "runAtPosition" item
  requireFieldAbsent "todo item" "proofState" item
  let codeActionItem ←
    match items with
    | Json.arr items =>
        match items[1]? with
        | some item => pure item
        | none => throw <| IO.userError "todo result: expected second item"
    | _ => throw <| IO.userError s!"todo result: expected items array, got {items.compress}"
  discard <| requireObjVal "todo code action item" "code_action" codeActionItem
  requireFieldAbsent "todo code action item" "codeAction" codeActionItem
  let unselectableItem ←
    match items with
    | Json.arr items =>
        match items[2]? with
        | some item => pure item
        | none => throw <| IO.userError "todo result: expected third item"
    | _ => throw <| IO.userError s!"todo result: expected items array, got {items.compress}"
  requireFieldAbsent "todo item without a position" "run_at_position" unselectableItem
  requireFieldAbsent "todo item without a position" "runAtPosition" unselectableItem
  discard <| requireObjVal "todo item without a position" "proof_state" unselectableItem

private def checkCodeActionResolveNormalization : IO Unit := do
  let rawResult := Json.mkObj [
    ("version", toJson (15 : Nat)),
    ("codeAction", Json.mkObj [
      ("title", toJson ("Replace fixture hole with zero" : String)),
      ("kind", toJson ("quickfix" : String))
    ])
  ]
  let normalized ← expectToolOk "normalize code_action_resolve result" <|
    Beam.Output.projectResponse (.broker .codeActionResolve)
      (Beam.Broker.Response.success rawResult)
  discard <| requireObjVal "code_action_resolve result" "code_action" normalized
  requireFieldAbsent "code_action_resolve result" "codeAction" normalized

private def checkPhase3OutputDetails : IO Unit := do
  let root : System.FilePath := "/tmp/beam-output-test-ws"
  let reqUri := System.Uri.pathToUri (root / "Demo.lean")
  let otherUri := System.Uri.pathToUri (root / "Other.lean")
  let editRange : Lean.Lsp.Range := {
    start := { line := 1, character := 0 }
    «end» := { line := 1, character := 5 }
  }
  -- 1. Compact code actions: same-file, cross-file, resource op, unresolved lazy, edit-less resolved.
  let sameFileEdit : Lean.Lsp.WorkspaceEdit := {
    changes? := some (Std.TreeMap.empty.insert reqUri #[{ range := editRange, newText := "rfl" }])
  }
  let crossFileEdit : Lean.Lsp.WorkspaceEdit := {
    changes? := some (Std.TreeMap.empty.insert otherUri #[{ range := editRange, newText := "exact h" }])
    documentChanges? := some #[.create { uri := System.Uri.pathToUri (root / "New.lean") }]
  }
  let rawTodo := Json.mkObj [
    ("uri", toJson reqUri),
    ("version", toJson (3 : Nat)),
    ("range", toJson editRange),
    ("items", Json.arr #[
      Json.mkObj [
        ("kind", toJson Beam.LSP.Todo.TodoKind.codeAction),
        ("range", toJson editRange),
        ("codeAction", toJson ({ title := "Same file", edit? := some sameFileEdit } : Lean.Lsp.CodeAction))
      ],
      Json.mkObj [
        ("kind", toJson Beam.LSP.Todo.TodoKind.codeAction),
        ("range", toJson editRange),
        ("codeAction", toJson ({ title := "Cross file", edit? := some crossFileEdit } : Lean.Lsp.CodeAction))
      ],
      Json.mkObj [
        ("kind", toJson Beam.LSP.Todo.TodoKind.codeAction),
        ("range", toJson editRange),
        ("codeAction", toJson ({ title := "Lazy unresolved", data? := some (Json.mkObj [("id", toJson (1 : Nat))]) } : Lean.Lsp.CodeAction))
      ],
      Json.mkObj [
        ("kind", toJson Beam.LSP.Todo.TodoKind.codeAction),
        ("range", toJson editRange),
        ("codeAction", toJson ({ title := "Resolved no edit" } : Lean.Lsp.CodeAction))
      ]
    ])
  ]
  let projectedTodo ← expectToolOk "project compact code actions" <|
    normalizeBrokerResponse (.leanOperation .todo) (Beam.Broker.Response.success rawTodo) (some root)
  let todoItems ← IO.ofExcept <| projectedTodo.getObjValAs? (Array Json) "items"
  let ca0 ← requireObjVal "same-file item" "code_action" todoItems[0]!
  let ca0Edits ← IO.ofExcept <| ca0.getObjValAs? (Array Json) "edits"
  require "same-file code action has 1 edit" (ca0Edits.size == 1)
  requireFieldAbsent "same-file edit omits redundant path" "path" ca0Edits[0]!
  requireFieldAbsent "resolved code action omits resolved field" "resolved" ca0
  let ca1 ← requireObjVal "cross-file item" "code_action" todoItems[1]!
  let ca1Edits ← IO.ofExcept <| ca1.getObjValAs? (Array Json) "edits"
  requireJsonString "cross-file edit preserves relative path" "path" "Other.lean" ca1Edits[0]!
  let ca1Ops ← IO.ofExcept <| ca1.getObjValAs? (Array Json) "resource_ops"
  require "cross-file code action preserves resource_ops" (ca1Ops.size == 1)
  requireJsonString "resource op names its kind" "kind" "create" ca1Ops[0]!
  requireJsonString "resource op path is workspace-relative" "path" "New.lean" ca1Ops[0]!
  requireFieldAbsent "resource op omits raw uri" "uri" ca1Ops[0]!
  let ca2 ← requireObjVal "unresolved lazy item" "code_action" todoItems[2]!
  requireJsonBool "unresolved lazy action marked resolved=false" "resolved" false ca2
  requireFieldAbsent "unresolved lazy action has no edits" "edits" ca2
  let ca3 ← requireObjVal "edit-less resolved item" "code_action" todoItems[3]!
  requireFieldAbsent "edit-less resolved action omits resolved" "resolved" ca3
  requireFieldAbsent "edit-less resolved action omits edits" "edits" ca3

  -- 1b. Edit paths are decided by the result's document URI, not by the caller's path text: an edit
  -- to `Demo.lean` from `Sub/Demo.lean` keeps its path, and a differently escaped URI for the same
  -- document does not.
  let subUri := System.Uri.pathToUri (root / "Sub" / "Demo.lean")
  let escapedReqUri := System.Uri.pathToUri root ++ "/Demo%2Elean"
  let pathTodo (documentUri editUri : String) : Json := Json.mkObj [
    ("uri", toJson documentUri),
    ("version", toJson (3 : Nat)),
    ("range", toJson editRange),
    ("items", Json.arr #[Json.mkObj [
      ("kind", toJson Beam.LSP.Todo.TodoKind.codeAction),
      ("range", toJson editRange),
      ("codeAction", toJson ({
        title := "Edit"
        edit? := some { changes? := some (Std.TreeMap.empty.insert editUri #[{ range := editRange, newText := "rfl" }]) }
      } : Lean.Lsp.CodeAction))
    ]])
  ]
  let firstEdit (label : String) (todo : Json) : IO Json := do
    let projected ← expectToolOk label <|
      normalizeBrokerResponse (.leanOperation .todo) (Beam.Broker.Response.success todo) (some root)
    let items ← IO.ofExcept <| projected.getObjValAs? (Array Json) "items"
    let action ← requireObjVal label "code_action" items[0]!
    let edits ← IO.ofExcept <| action.getObjValAs? (Array Json) "edits"
    pure edits[0]!
  let sameNameEdit ← firstEdit "same file name in another directory" (pathTodo subUri reqUri)
  requireJsonString "edit to a same-named file elsewhere keeps its path" "path" "Demo.lean" sameNameEdit
  let escapedEdit ← firstEdit "escaped spelling of the document URI" (pathTodo reqUri escapedReqUri)
  requireFieldAbsent "escaped URI for the same document omits path" "path" escapedEdit

  -- 2. Empty hover returns explicit contents: null.
  let emptyHover ← expectToolOk "empty hover projection" <|
    Beam.Output.projectResponse (.broker .hover)
      (Beam.Broker.Response.success Json.null (documentVersion? := some 4)) (some root)
  let hoverContents ← requireObjVal "empty hover contents" "contents" emptyHover
  require "empty hover contents is null" (hoverContents == Json.null)
  requireJsonInt "empty hover version" "version" 4 emptyHover

  -- 3. blocking_diagnostics preserves save_blocking and completion_blocking.
  let blockingSync : Beam.Broker.SyncFileResult := {
    path := "Demo.lean"
    version := 5
    diagnostics := { counts := { error := 1 } }
    readiness := {
      saveReady := false
      reason := "blockingErrors"
      blockingErrorCount := 1
      blockingDiagnostics := #[{
        range := editRange
        severity? := some .error
        message := "type mismatch"
        saveBlocking := true
        completionBlocking := true
      }]
      blockingMessages := #[{ message := "elaboration failed", saveBlocking := true, completionBlocking := false }]
    }
  }
  let projectedSync ← expectToolOk "blocking sync projection" <|
    Beam.Output.projectResponse (.broker .syncFile) (Beam.Broker.Response.success (toJson blockingSync))
  let readiness ← requireObjVal "blocking sync readiness" "readiness" projectedSync
  let bds ← IO.ofExcept <| readiness.getObjValAs? (Array Json) "blocking_diagnostics"
  requireJsonBool "blocking diagnostic keeps save_blocking" "save_blocking" true bds[0]!
  requireJsonBool "blocking diagnostic keeps completion_blocking" "completion_blocking" true bds[0]!
  let bms ← IO.ofExcept <| readiness.getObjValAs? (Array Json) "blocking_messages"
  requireJsonBool "blocking message keeps save_blocking" "save_blocking" true bms[0]!
  requireFieldAbsent "blocking message omits false completion_blocking" "completion_blocking" bms[0]!

  -- 4. References are ordered by the broker (requested document first, then URI and range) before
  -- truncation; the projection reports total/truncated only when truncated.
  let laterRange : Lean.Lsp.Range := { start := { line := 9, character := 0 }, «end» := { line := 9, character := 3 } }
  let unordered : Array Lean.Lsp.Location := #[
    { uri := otherUri, range := editRange },
    { uri := reqUri, range := laterRange },
    { uri := reqUri, range := editRange }
  ]
  let ordered := Beam.Broker.ReferencesResult.ofLocations reqUri unordered none
  require "references keep every location without a limit" (ordered.locations.size == 3 && !ordered.truncated)
  require "references list the requested document first, by range"
    (ordered.locations.map (·.uri) == #[reqUri, reqUri, otherUri] &&
      ordered.locations[0]!.range == editRange && ordered.locations[1]!.range == laterRange)
  let reversed := Beam.Broker.ReferencesResult.ofLocations reqUri unordered.reverse (some 2)
  require "reference truncation is independent of Lean's order"
    (reversed.locations == ordered.locations.extract 0 2 && reversed.total == 3 && reversed.truncated)
  let cappedRefs ← expectToolOk "capped references projection" <|
    normalizeBrokerResponse (.leanOperation .references)
      (Beam.Broker.Response.success (toJson reversed)) (some root)
  let cappedLocs ← IO.ofExcept <| cappedRefs.getObjValAs? (Array Json) "locations"
  require "capped references returns 2 locations" (cappedLocs.size == 2)
  requireJsonInt "capped references total is 3" "total" 3 cappedRefs
  requireJsonBool "capped references sets truncated" "truncated" true cappedRefs
  requireJsonString "capped references relative path 0" "path" "Demo.lean" cappedLocs[0]!
  requireJsonString "capped references relative path 1" "path" "Demo.lean" cappedLocs[1]!
  let fullRefs ← expectToolOk "untruncated references projection" <|
    normalizeBrokerResponse (.leanOperation .references)
      (Beam.Broker.Response.success (toJson ordered)) (some root)
  requireFieldAbsent "untruncated references omit total" "total" fullRefs
  requireFieldAbsent "untruncated references omit truncated" "truncated" fullRefs
  match Beam.Mcp.leanOperationToBrokerRequest .references "local:/repo"
      (sampleToolArguments .references) with
  | .ok { payload := .references request, .. } =>
      require "MCP references apply the default limit"
        (request.limit? == some Beam.Lean.referencesDefaultLimit)
  | _ => throw <| IO.userError "MCP references sample did not build a references request"
  require "CLI references request applies no limit"
    (match (Beam.Cli.leanReferencesRequest "Demo.lean" 1 0 0).payload with
     | .references request => request.limit?.isNone
     | _ => false)

  -- 4b. Definition accepts LocationLink results and selects the target selection range.
  let selectionRange : Lean.Lsp.Range := { start := { line := 3, character := 4 }, «end» := { line := 3, character := 8 } }
  let linkDef ← expectToolOk "definition LocationLink projection" <|
    normalizeBrokerResponse (.leanOperation .definition)
      (Beam.Broker.Response.success (toJson #[({
        originSelectionRange? := none
        targetUri := otherUri
        targetRange := editRange
        targetSelectionRange := selectionRange
      } : Lean.Lsp.LocationLink)])) (some root)
  let linkLocs ← IO.ofExcept <| linkDef.getObjValAs? (Array Json) "locations"
  requireJsonString "definition link path is workspace-relative" "path" "Other.lean" linkLocs[0]!
  let expectedSelectionRange : Lean.Lsp.Range :=
    { start := { line := 4, character := 4 }, «end» := { line := 4, character := 8 } }
  require "definition link uses targetSelectionRange with 1-based lines"
    ((linkLocs[0]!.getObjValAs? Lean.Lsp.Range "range").toOption == some expectedSelectionRange)
  discard <| expectToolError "definition rejects an unknown result shape" "invalidResult" <|
    normalizeBrokerResponse (.leanOperation .definition)
      (Beam.Broker.Response.success (Json.mkObj [("unexpected", toJson true)]))
  let cliDef ← expectToolOk "CLI definition uses workspaceRoot? for relative paths" <|
    (Beam.Cli.prepareOperationResponse (.broker .definition)
      (Beam.Broker.Response.success (Json.arr #[Json.mkObj [("uri", toJson otherUri), ("range", toJson editRange)]]))
      (workspaceRoot? := some root)).map (·.json)
  let cliDefRes ← requireObjVal "CLI definition result" "result" cliDef
  let cliDefLocs ← IO.ofExcept <| cliDefRes.getObjValAs? (Array Json) "locations"
  requireJsonString "CLI definition path is workspace-relative" "path" "Other.lean" cliDefLocs[0]!

  -- 5. Multiline goal hypothesis indents continuation lines.
  let multilineGoals : Beam.LSP.Lib.ProofState := {
    goals := #[{
      hyps := #[{ names := #["h"], type := "∀ x : Nat,\nx = x" }]
      target := "True"
    }]
  }
  let projectedGoals ← expectToolOk "multiline goal projection" <|
    Beam.Output.projectResponse (.broker .goals) (Beam.Broker.Response.success (toJson multilineGoals))
  let goalStrings ← IO.ofExcept <| projectedGoals.getObjValAs? (Array String) "goals"
  require s!"multiline hypothesis indented: {goalStrings[0]!}"
    (goalStrings[0]! == "h : ∀ x : Nat,\n  x = x\n⊢ True")

  -- 6. Version disagreement retains observed_response evidence.
  let versionMismatchResp := Beam.Broker.Response.success (Json.mkObj [("version", toJson (2 : Nat))])
    (documentVersion? := some 3)
  let versionErr ← expectToolError "version disagreement retains observed_response" "invalidResult" <|
    Beam.Output.projectResponse .opaque versionMismatchResp
  let errData := versionErr.data?.getD Json.null
  discard <| requireObjVal "version disagreement data has observed_response" "observed_response" errData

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
  checkRunAtNormalization
  checkSyncAndSaveNormalization
  checkCrossSurfaceResultParity
  checkProfileWireRoundTrip
  checkProfileLabelOmission
  checkCrossSurfaceErrorParity
  checkBrokerFailureCodeCompleteness
  checkSaveImportsChangedProjection
  checkErrorProjectionFallbacks
  checkControlProjectionCatalog
  checkTypedErrorDataProjection
  checkExplicitResultScope
  checkProjectionFailureEvidence
  checkTransportErrorNormalization
  checkTodoNormalization
  checkCodeActionResolveNormalization
  checkPhase3OutputDetails
  checkTodoScannerLiterals

end BeamTest.Broker.McpProjectionTest

def main := BeamTest.Broker.McpProjectionTest.main
