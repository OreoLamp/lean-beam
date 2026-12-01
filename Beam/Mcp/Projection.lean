/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Lean.Operation
import Beam.Output
import Beam.JsonSchema
import Beam.Mcp.Json
import Beam.Version
import Beam.Workspace
import Beam.LSP.Lib.Goal
import Beam.LSP.RunAt

open Lean

namespace Beam.Mcp

open Beam.Output

/--
Agent-facing MCP tool names supported by the Lean projection.

This is intentionally smaller than the broker and LSP surfaces. In particular, raw LSP method names
such as `$/lean/runAt` are not accepted here.
-/
inductive ToolName where
  | beamVersion
  | leanDropWorkspace
  | leanOperation (operation : Beam.Lean.Operation)
  deriving BEq, Repr

private def leanOperationToolKey (operation : Beam.Lean.Operation) : String :=
  "lean_" ++ operation.key

def ToolName.leanOperationTools : Array ToolName :=
  Beam.Lean.Operation.all.map ToolName.leanOperation

def ToolName.all : Array ToolName :=
  #[
    .beamVersion,
    .leanDropWorkspace
  ] ++ ToolName.leanOperationTools

def ToolName.key (tool : ToolName) : String :=
  match tool with
  | .beamVersion => "beam_version"
  | .leanDropWorkspace => "lean_drop_workspace"
  | .leanOperation operation => leanOperationToolKey operation

def ToolName.fromKey? (key : String) : Option ToolName :=
  ToolName.all.find? (fun tool => tool.key == key)

instance : ToJson ToolName where
  toJson tool := toJson tool.key

instance : FromJson ToolName where
  fromJson?
    | .str key =>
        match ToolName.fromKey? key with
        | some tool => .ok tool
        | none => .error s!"expected Lean MCP tool name, got {toJson key |>.compress}"
    | j => .error s!"expected Lean MCP tool name, got {j.compress}"

/--
Effective MCP tool effect annotations, including the protocol defaults. Serialization emits only
fields whose values differ from those defaults.
-/
structure ToolEffectAnnotations where
  readOnlyHint : Bool := false
  destructiveHint : Bool := true
  idempotentHint : Bool := false
  deriving BEq, Repr

def ToolEffectAnnotations.toJson? (annotations : ToolEffectAnnotations) : Option Json :=
  let fields :=
    (if annotations.readOnlyHint then
      [("readOnlyHint", toJson true)]
    else
      []) ++
    (if !annotations.destructiveHint then
      [("destructiveHint", toJson false)]
    else
      []) ++
    (if annotations.idempotentHint then
      [("idempotentHint", toJson true)]
    else
      [])
  if fields.isEmpty then none else some <| Json.mkObj fields

/--
Advisory MCP classification of each tool's Beam-managed effects. Speculative execution is not an OS
sandbox for user-supplied Lean code, and versionless read-only queries implicitly sync on-disk text.
-/
def ToolName.annotations : ToolName → ToolEffectAnnotations
  | .beamVersion
  | .leanOperation .runAt
  | .leanOperation .hover
  | .leanOperation .definition
  | .leanOperation .references
  | .leanOperation .goals
  | .leanOperation .todo
  | .leanOperation .search => { readOnlyHint := true }
  | .leanDropWorkspace
  | .leanOperation .close => { idempotentHint := true }
  | .leanOperation _ => {}

/-- Decode one MCP tool call into its workspace-bound broker request and presentation choices. -/
def leanOperationDecode
    (operation : Beam.Lean.Operation)
    (workspaceId : Beam.Workspace.WorkspaceId)
    (input : Json) : Except String (Beam.Broker.Request × Beam.Lean.Presentation) := do
  let operationInput ←
    match input with
    | .obj fields => pure <| Json.obj (fields.erase "workspace")
    | other => throw s!"Lean operation input must be an object, got {other.compress}"
  let (req, presentation) ← operation.decode operationInput
  pure ({ req with workspaceId? := some workspaceId }, presentation)

def leanOperationToBrokerRequest
    (operation : Beam.Lean.Operation)
    (workspaceId : Beam.Workspace.WorkspaceId)
    (input : Json) : Except String Beam.Broker.Request :=
  (·.1) <$> leanOperationDecode operation workspaceId input

def beamVersionDescription : String :=
  "Return the running Lean Beam MCP server identity for bug reports and refresh checks."

/-- Rules shared by every tool, stated once instead of in each tool description. -/
def serverInstructions : String :=
  String.intercalate " " [
    "Use an explicit local workspace descriptor on every workspace-bound Beam tool call.",
    Beam.Lean.sourceFileInvariant,
    "Edit and save files with your own tools, then call lean_sync to check readiness; omit version on read queries to sync automatically, or pass version during multi-step positional work to guard against concurrent edits.",
    "Line numbers are 1-based; character offsets are 0-based UTF-16 code units.",
    "For detailed live updates, clients can pass `tools/call` `_meta.progressToken`; without one,",
    "Beam emits at most one `beam.status` notice when setup or a slow call is detected and the",
    "request's logging policy admits notice-level events."
  ]

open Beam.JsonSchema in
def emptyInputSchema : Json :=
  inputObject [] #[]

private def workspaceDescriptorSchema : Json :=
  Json.mkObj [
    ("type", toJson "object"),
    ("description", toJson "Explicit local Lean workspace descriptor."),
    ("properties", Json.mkObj [
      ("root", Beam.JsonSchema.string "Absolute Lean/Lake project root path.")
    ]),
    ("required", toJson (#["root"] : Array String)),
    ("additionalProperties", toJson false)
  ]

def dropWorkspaceDescription : String :=
  String.intercalate " " [
    "Evict one local Lean workspace cache.",
    "A later request recreates it lazily."
  ]

open Beam.JsonSchema in
def dropWorkspaceInputSchema : Json :=
  inputObject [
    ("workspace", workspaceDescriptorSchema)
  ] #["workspace"]

private def schemaWithWorkspace (schema : Json) : Json :=
  match Beam.JsonSchema.withRequiredProperty schema "workspace" workspaceDescriptorSchema with
  | .ok schema => schema
  | .error err => panic! s!"invalid generated Lean operation schema: {err}"

/-- Minimal descriptor for the MCP tool list. -/
structure ToolDescriptor where
  name : ToolName
  description : String
  inputSchema : Json
  annotations : ToolEffectAnnotations

def toolNames : Array ToolName :=
  ToolName.all

def ToolName.descriptor (tool : ToolName) : ToolDescriptor :=
  let (description, inputSchema) :=
    match tool with
    | .beamVersion => (beamVersionDescription, emptyInputSchema)
    | .leanOperation op =>
        (op.description (syncOperation := "lean_sync"), schemaWithWorkspace op.inputSchema)
    | .leanDropWorkspace => (dropWorkspaceDescription, dropWorkspaceInputSchema)
  { name := tool, description, inputSchema, annotations := tool.annotations }

def toolDescriptors : Array ToolDescriptor :=
  toolNames.map ToolName.descriptor

/-- Reject fields outside the closed schema advertised for one MCP tool. -/
def ToolName.validateInputFields (tool : ToolName) (input : Json) : Except String Unit :=
  Beam.JsonSchema.validateInputFields tool.key tool.descriptor.inputSchema input

abbrev RunAtInput := Beam.Lean.RunAtInput
abbrev PositionInput := Beam.Lean.PositionInput
abbrev ReferencesInput := Beam.Lean.ReferencesInput
abbrev GoalsInput := Beam.Lean.GoalsInput
abbrev TodoInput := Beam.Lean.TodoInput
abbrev SearchInput := Beam.Lean.SearchInput
abbrev PathInput := Beam.Lean.PathInput
abbrev SyncInput := Beam.Lean.SyncInput
abbrev SaveInput := Beam.Lean.SaveInput

/-- Project a broker response using the dispatched broker operation. -/
def normalizeBrokerResponseForRequest
    (req : Beam.Broker.Request)
    (resp : Beam.Broker.Response)
    (workspaceRoot? : Option System.FilePath := none) : Except Beam.Output.OutputError Beam.Output.ProjectedResponse :=
  Beam.Output.projectResponseTyped (.ofRequest req) resp workspaceRoot?

end Beam.Mcp
