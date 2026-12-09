/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Mcp.Projection
import Beam.Mcp.Protocol
import BeamTest.Assert

open Lean
open BeamTest.Assert.Pure

/-! Public tool names, descriptors, and budgets. Operation parsing has its own test owner. -/

namespace BeamTest.Mcp.DiscoveryTest

private def objectKeys (label : String) (json : Json) : Except String (Array String) := do
  match json with
  | .obj fields => pure <| fields.foldl (init := #[]) fun keys key _ => keys.push key
  | other => throw s!"{label}: expected object, got {other.compress}"

private def requireExactKeys (label : String) (json : Json) (expected : Array String) : Except String Unit := do
  let actual ← objectKeys label json
  require s!"{label}: expected fields {expected}, got {actual}"
    (actual.size == expected.size && expected.all actual.contains)

private def requireTool (tools : Array Json) (name : String) : Except String Json := do
  match tools.find? (fun tool => (tool.getObjValAs? String "name").toOption == some name) with
  | some tool => pure tool
  | none => throw s!"tools/list is missing {name}"

private def requireToolDescription (tools : Array Json) (name : String) : Except String String := do
  let tool ← requireTool tools name
  expectOk s!"{name} description" (tool.getObjValAs? String "description")

def toolNames : Except String Unit := do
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
    let actual ← expectOk s!"decode {key}" (fromJson? (α := Beam.Mcp.ToolName) (Json.str key))
    require s!"decode {key}: expected {repr expected}, got {repr actual}" (actual == expected)
  for removed in #[
      "beam_stats", "beam_feedback_report", "lean_update", "lean_refresh", "lean_close_save",
      "lean_run_at_handle", "lean_run_with", "lean_run_with_linear", "lean_release",
      "lean_signature_help", "lean_document_symbols", "lean_workspace_symbols",
      "lean_code_action_resolve", "$/lean/runAt", "lean_request_at"
    ] do
    match fromJson? (α := Beam.Mcp.ToolName) (Json.str removed) with
    | .ok tool => throw s!"removed or raw name {removed} decoded as {repr tool}"
    | .error _ => pure ()

def descriptionBudget : Except String Unit := do
  for operation in Beam.Lean.Operation.all do
    require s!"shared {operation.key} description contains MCP transport guidance"
      (!operation.description.contains "tools/call" && !operation.description.contains "progressToken")
  let descriptionChars := Beam.Mcp.toolDescriptors.foldl (fun total descriptor =>
    total + descriptor.description.length) 0
  require s!"tool descriptions exceed the 3000 character budget ({descriptionChars})"
    (descriptionChars ≤ 3000)

def schemaUtility : Except String Unit := do
  let empty := Json.mkObj [
    ("$schema", toJson "https://json-schema.org/draft/2020-12/schema"),
    ("type", toJson "object"),
    ("properties", Json.mkObj []),
    ("required", toJson (#[] : Array String)),
    ("additionalProperties", toJson false)
  ]
  let property := Json.mkObj [
    ("type", toJson "string"),
    ("description", toJson "Workspace selector.")
  ]
  let augmented ← expectOk "augment object schema" <|
    Beam.JsonSchema.withRequiredProperty empty "workspace" property
  let properties ← requireObjVal "augmented schema" "properties" augmented
  require "schema utility installs the authored property schema"
    ((properties.getObjVal? "workspace").toOption == some property)
  let required ← expectOk "augmented required fields" (augmented.getObjValAs? (Array String) "required")
  require "schema utility adds the new required key exactly once" (required == #["workspace"])
  let alreadyRequired := Json.mkObj [
    ("properties", Json.mkObj [("workspace", property)]),
    ("required", toJson (#["workspace"] : Array String))
  ]
  let unchanged ← expectOk "preserve existing required key" <|
    Beam.JsonSchema.withRequiredProperty alreadyRequired "workspace" property
  let unchangedRequired ← expectOk "existing required fields" (unchanged.getObjValAs? (Array String) "required")
  require "schema utility does not duplicate an existing required key"
    (unchangedRequired == #["workspace"])
  for (label, malformed) in #[
      ("missing properties", Json.mkObj [("required", toJson (#[] : Array String))]),
      ("missing required", Json.mkObj [("properties", Json.mkObj [])]),
      ("non-object properties", Json.mkObj [
        ("properties", toJson "bad"), ("required", toJson (#[] : Array String))
      ]),
      ("non-array required", Json.mkObj [
        ("properties", Json.mkObj []), ("required", toJson "bad")
      ])
    ] do
    match Beam.JsonSchema.withRequiredProperty malformed "workspace" property with
    | .ok result => throw s!"{label} schema was augmented: {result.compress}"
    | .error _ => pure ()

private def checkDescriptionContracts (tools : Array Json) : Except String Unit := do
  for rule in [Beam.Lean.sourceFileInvariant, "_meta.progressToken", "workspace descriptor"] do
    require s!"server instructions omit '{rule}'" (Beam.Mcp.serverInstructions.contains rule)
  for tool in tools do
    let name ← expectOk "tool description name" (tool.getObjValAs? String "name")
    let description ← expectOk s!"{name} description" (tool.getObjValAs? String "description")
    require s!"{name} repeats transport-wide progress guidance" (!description.contains "progressToken")
  let runAt ← requireToolDescription tools "lean_run_at"
  require "lean_run_at documents speculative text and recovery path"
    (runAt.contains "not persisted as source" && runAt.contains "first edit and save the Lean file" &&
      runAt.contains "then call lean_sync")
  require "lean_run_at documents the OS/IO boundary"
    (runAt.contains "not an OS sandbox" && runAt.contains "may perform IO")
  let sync ← requireToolDescription tools "lean_sync"
  require "lean_sync distinguishes saved source from speculative text"
    (sync.contains "Read the current on-disk Lean source" && sync.contains "Never applies speculative text")
  let save ← requireToolDescription tools "lean_save"
  require "lean_save explains build artifacts" (save.contains "Lean/Lake build artifacts")
  let close ← requireToolDescription tools "lean_close"
  require "lean_close documents deleted source behavior"
    (close.contains "deleted source" && !close.contains "save=true")

def toolsList : Except String Unit := do
  let result := Beam.Mcp.toolsListResult
  let toolsJson ← requireObjVal "tools/list result" "tools" result
  let tools ← expectOk "tools/list tools array" (fromJson? (α := Array Json) toolsJson)
  let expected : Array (String × Array String × Array String × Option Json) := #[
    ("beam_version", #[], #[], some <| Json.mkObj [("readOnlyHint", toJson true)]),
    ("lean_drop_workspace", #["workspace"], #["workspace"], some <| Json.mkObj [("idempotentHint", toJson true)]),
    ("lean_sync", #["path", "diagnostics", "refresh", "compact", "workspace"], #["path", "workspace"], none),
    ("lean_run_at", #["path", "line", "character", "text", "profile", "version", "workspace"], #["path", "line", "character", "text", "workspace"], some <| Json.mkObj [("readOnlyHint", toJson true)]),
    ("lean_goals", #["path", "line", "character", "mode", "version", "workspace"], #["path", "line", "character", "workspace"], some <| Json.mkObj [("readOnlyHint", toJson true)]),
    ("lean_todo", #["path", "version", "start_line", "start_character", "end_line", "end_character", "kinds", "workspace"], #["path", "workspace"], some <| Json.mkObj [("readOnlyHint", toJson true)]),
    ("lean_search", #["path", "version", "query", "module_prefix", "kind", "limit", "workspace"], #["path", "workspace"], some <| Json.mkObj [("readOnlyHint", toJson true)]),
    ("lean_hover", #["path", "line", "character", "version", "workspace"], #["path", "line", "character", "workspace"], some <| Json.mkObj [("readOnlyHint", toJson true)]),
    ("lean_definition", #["path", "line", "character", "version", "workspace"], #["path", "line", "character", "workspace"], some <| Json.mkObj [("readOnlyHint", toJson true)]),
    ("lean_references", #["path", "line", "character", "version", "include_declaration", "limit", "workspace"], #["path", "line", "character", "workspace"], some <| Json.mkObj [("readOnlyHint", toJson true)]),
    ("lean_save", #["path", "diagnostic_scope", "workspace"], #["path", "workspace"], none),
    ("lean_close", #["path", "workspace"], #["path", "workspace"], some <| Json.mkObj [("idempotentHint", toJson true)])
  ]
  let actualNames ← tools.mapM fun tool => expectOk "tool name" (tool.getObjValAs? String "name")
  let expectedNames := expected.map (·.1)
  require "tools/list has exactly the authored public name set"
    (tools.size == expectedNames.size && expectedNames.all actualNames.contains)
  for (name, propertyNames, required, annotations?) in expected do
    let tool ← requireTool tools name
    let schema ← requireObjVal name "inputSchema" tool
    requireJsonString s!"{name} schema" "$schema" "https://json-schema.org/draft/2020-12/schema" schema
    requireJsonString s!"{name} schema" "type" "object" schema
    requireJsonBool s!"{name} schema" "additionalProperties" false schema
    let properties ← requireObjVal s!"{name} schema" "properties" schema
    requireExactKeys s!"{name} properties" properties propertyNames
    if name == "lean_run_at" then
      let profile ← requireObjVal name "profile" properties
      requireJsonString "lean_run_at profile schema" "type" "boolean" profile
    let actualRequired ← expectOk s!"{name} required" (schema.getObjValAs? (Array String) "required")
    require s!"{name} requires exactly {required}, got {actualRequired}"
      (actualRequired.size == required.size && required.all actualRequired.contains)
    if required.contains "workspace" then
      let workspace ← requireObjVal s!"{name} properties" "workspace" properties
      requireJsonString s!"{name} workspace schema" "type" "object" workspace
      requireJsonBool s!"{name} workspace schema" "additionalProperties" false workspace
      let workspaceProperties ← requireObjVal s!"{name} workspace schema" "properties" workspace
      requireExactKeys s!"{name} workspace properties" workspaceProperties #["root"]
      let workspaceRequired ← expectOk s!"{name} workspace required"
        (workspace.getObjValAs? (Array String) "required")
      require s!"{name} workspace requires exactly root" (workspaceRequired == #["root"])
      let root ← requireObjVal s!"{name} workspace properties" "root" workspaceProperties
      requireJsonString s!"{name} workspace root schema" "type" "string" root
    match annotations? with
    | some expectedAnnotations =>
        let actualAnnotations ← requireObjVal name "annotations" tool
        require s!"{name} annotations differ from the protocol contract"
          (actualAnnotations == expectedAnnotations)
    | none => requireFieldAbsent name "annotations" tool

  let sync ← requireTool tools "lean_sync"
  let syncSchema ← requireObjVal "lean_sync schema" "inputSchema" sync
  let syncProperties ← requireObjVal "lean_sync schema" "properties" syncSchema
  let diagnostics ← requireObjVal "lean_sync schema" "diagnostics" syncProperties
  let diagnosticsEnum ← requireObjVal "lean_sync diagnostics schema" "enum" diagnostics
  require "lean_sync scope enum is errors/all"
    (diagnosticsEnum == toJson (#["errors", "all"] : Array String))
  let refs ← requireTool tools "lean_references"
  let refsSchema ← requireObjVal "lean_references schema" "inputSchema" refs
  let refsProperties ← requireObjVal "lean_references schema" "properties" refsSchema
  let refsLimit ← requireObjVal "lean_references schema" "limit" refsProperties
  require "lean_references limit has minimum one" ((refsLimit.getObjValAs? Nat "minimum").toOption == some 1)
  require "lean_references limit has maximum 200" ((refsLimit.getObjValAs? Nat "maximum").toOption == some 200)
  let save ← requireTool tools "lean_save"
  let saveSchema ← requireObjVal "lean_save schema" "inputSchema" save
  let saveProperties ← requireObjVal "lean_save schema" "properties" saveSchema
  let saveScope ← requireObjVal "lean_save schema" "diagnostic_scope" saveProperties
  let saveEnum ← requireObjVal "lean_save diagnostic scope" "enum" saveScope
  require "lean_save diagnostic scope enum is errors/all"
    (saveEnum == toJson (#["errors", "all"] : Array String))
  checkDescriptionContracts tools

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"mcp.tool-names", fun () => toolNames⟩,
  ⟨"mcp.description-budget", fun () => descriptionBudget⟩,
  ⟨"mcp.schema-augmentation", fun () => schemaUtility⟩,
  ⟨"mcp.tools-list", fun () => toolsList⟩
]

end BeamTest.Mcp.DiscoveryTest
