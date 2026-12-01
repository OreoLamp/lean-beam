/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Lean
import Beam.JsonFields
import Beam.CommandInvocation
import Beam.Broker.Errors
import Beam.Broker.Protocol
import Beam.Broker.OpenDocs
import Beam.Broker.StaleDirectDeps
import Beam.Workspace.Protocol
import Beam.LSP.Save
import Beam.LSP.RunAt
import Beam.LSP.Lib.Goal
import Beam.LSP.Search
import Beam.LSP.Todo

open Lean

namespace Beam.Output

/-- Public JSON encoding for an LSP position: 1-based line, 0-based UTF-16 character. -/
def publicPositionJson (pos : Lean.Lsp.Position) : Json :=
  Json.mkObj [("line", toJson (pos.line + 1)), ("character", toJson pos.character)]

/-- Public JSON encoding for an LSP range: 1-based lines, 0-based UTF-16 characters. -/
def publicRangeJson (range : Lean.Lsp.Range) : Json :=
  Json.mkObj [("start", publicPositionJson range.start), ("end", publicPositionJson range.«end»)]

def documentProgressJson (progress : Beam.Broker.SyncFileProgress) : Json := Json.mkObj <|
  [
    ("updates", toJson progress.updates),
    ("done", toJson progress.done)
  ] ++
  (match progress.rangeStartLine? with
  | some line => [("range_start_line", toJson line)]
  | none => []) ++
  (match progress.rangeEndLine? with
  | some line => [("range_end_line", toJson line)]
  | none => [])

/-- One stale direct dependency hint in a `syncBarrierIncomplete` error. -/
structure StaleDirectDep where
  module : String
  path : String
  needsSave : Bool
  deriving BEq, Repr

/-- One workspace-normalized location entry shared by definition and reference results. -/
structure LocationEntry where
  path : String
  range : Lean.Lsp.Range
  deriving BEq

/-- One flattened text edit from a code action workspace edit. -/
structure TextEditEntry where
  path? : Option String := none
  range : Lean.Lsp.Range
  newText : String

/-- One file resource operation from a code action workspace edit, with workspace-normalized paths
and the LSP options that decide its filesystem behavior. -/
inductive ResourceOpEntry where
  | create (path : String) (options? : Option Lean.Lsp.CreateFile.Options)
  | rename (oldPath newPath : String) (options? : Option Lean.Lsp.CreateFile.Options)
  | delete (path : String) (options? : Option Lean.Lsp.DeleteFile.Options)

/-- One compacted code action ready for JSON or plain-text rendering. -/
structure CompactCodeAction where
  title : String
  unresolved : Bool := false
  edits : Array TextEditEntry := #[]
  resourceOps : Array ResourceOpEntry := #[]

/-- Typed broker/output error data shared by CLI JSON and MCP plain-text rendering. -/
inductive ErrorData where
  | workerRecovery (recovery : Beam.Broker.WorkerRecovery) (originalData? : Option Json)
  | versionMismatch (expectedVersion acceptedVersion : Nat) (currentVersion? : Option Nat) (uri? : Option String)
  | documentState (reason : String) (uri : String) (currentVersion? : Option Nat)
  | textHashMismatch (expectedHash actualHash : Nat) (uri : String)
  /-- A sync receipt, with an optional producer reason; a reason always refers to `sync.path`. -/
  | syncError (sync : Beam.Broker.SyncFileResult) (reason? : Option String)
  | saveSetup (reason path : String)
  | saveImportsChanged (sync : Beam.Broker.SyncFileResult) (path : String)
      (changedImports unresolvedImports : Array String) (recoveryPlan : Array Beam.Broker.RecoveryStep)
  | savedDocumentChanged (saved : Beam.Broker.SaveOleanResult) (currentVersion? : Option Nat)
  | savedFailure (saved : Beam.Broker.SaveOleanResult) (originalData? : Option Json)
  | staleSync (targetPath : String) (staleDirectDeps : Array StaleDirectDep)
      (saveDeps : Array String) (completionBlockingDiagnostics : Array Beam.Broker.SyncBlockingDiagnostic)
      (recoveryPlan : Array Beam.Broker.RecoveryStep)
  | cleanupFailure (operation status : String) (error? : Option Json)
      (processJob? temporaryDirectory? outputCapture? : Option String)
      (operationResponse? : Option Json)
  | unconfirmedOperation (operationMayHaveCompleted : Bool)
  | helperError (helperError : Json)
  | observedResponse (response : Beam.Broker.Response)
  | projectionFailure (projectionError : String) (originalData : Json)
  | control (json : Json)
  | opaque (originalData : Json)

/-- A transport-neutral presentation error. `typedData?` is the only stored form of its data:
recognized Beam-owned data is typed, and unrecognized data or opaque evidence keeps its supplied JSON
inside `ErrorData.opaque`/`ErrorData.control`. The public JSON form is derived by `data?`. -/
structure OutputError where
  code : String
  message : String := ""
  typedData? : Option ErrorData := none
  documentProgress? : Option Beam.Broker.SyncFileProgress := none
  deriving Inhabited

namespace OutputError

def invalidResult (message : String) : OutputError := { code := "invalidResult", message }

def invalidInput (message : String) : OutputError := { code := "invalidInput", message }

end OutputError

/-- Result family selects a typed public projection without inspecting a result envelope. -/
inductive Operation where
  | broker (op : Beam.Broker.Op)
  | closeSave
  | globalStats
  | workspaceStats
  | globalOpenDocs
  | workspaceOpenDocs
  | opaque
  deriving BEq, Repr

namespace Operation

def ofRequest (request : Beam.Broker.Request) : Operation :=
  match request.payload with
  | .stats => if request.workspaceId?.isSome then .workspaceStats else .globalStats
  | .openDocs => if request.workspaceId?.isSome then .workspaceOpenDocs else .globalOpenDocs
  | .close close =>
      if close.saveArtifacts?.getD false then .closeSave else .broker .close
  | payload => .broker payload.op

end Operation

/-- One normalized public runAt message. -/
private def runAtMessageJson (message : Beam.LSP.RunAt.Message) : Json := Json.mkObj [
  ("severity", toJson message.severity),
  ("text", toJson message.text)
]

private def indentContinuationLines (s : String) (indent : String := "  ") : String :=
  match s.splitOn "\n" with
  | [] => ""
  | first :: rest => String.intercalate "\n" (first :: rest.map (indent ++ ·))

private def renderGoalHyp (hyp : Beam.LSP.Lib.GoalHyp) : String :=
  let lhs := String.intercalate " " hyp.names.toList
  let ty := indentContinuationLines hyp.type
  let base := if lhs.isEmpty then ty else s!"{lhs} : {ty}"
  match hyp.value? with
  | some value => s!"{base} := {indentContinuationLines value}"
  | none => base

def renderGoal (goal : Beam.LSP.Lib.Goal) : String :=
  let header :=
    match goal.userName? with
    | some name => if name.isEmpty then [] else [s!"case {name}"]
    | none => []
  let hyps := goal.hyps.toList.map renderGoalHyp
  let target := s!"{goal.goalPrefix}{goal.target}"
  String.intercalate "\n" (header ++ hyps ++ [target])

private def proofStateJson (proofState : Beam.LSP.Lib.ProofState) : Json := Json.mkObj [
  ("goals", Json.arr <| proofState.goals.map (toJson ∘ renderGoal))
]

structure RunAtBrokerResult where
  success : Bool := true
  basis? : Option Beam.LSP.RunAt.ExecutionBasis := none
  messages : Array Beam.LSP.RunAt.Message := #[]
  traces : Array String := #[]
  handle? : Option Beam.Broker.Handle := none
  proofState? : Option Beam.LSP.Lib.ProofState := none
  profile? : Option Beam.LSP.RunAt.Profile.Result := none

private def optionalField? [FromJson α] (json : Json) (name : String) : Except String (Option α) := do
  match json.getObjVal? name with
  | .ok value =>
      match fromJson? value with
      | .ok decoded => pure (some decoded)
      | .error error => throw s!"invalid '{name}': {error}"
  | .error _ => pure none

instance : FromJson RunAtBrokerResult where
  fromJson? json := do
    requireOnlyJsonFields "runAt result" #["success", "basis", "messages", "traces", "handle", "proofState", "profile"] json
    let success ← json.getObjValAs? Bool "success"
    let basis? ← optionalField? (α := Beam.LSP.RunAt.ExecutionBasis) json "basis"
    let messages ← json.getObjValAs? (Array Beam.LSP.RunAt.Message) "messages"
    let traces ← json.getObjValAs? (Array String) "traces"
    let handle? ← optionalField? (α := Beam.Broker.Handle) json "handle"
    let proofState? ← optionalField? (α := Beam.LSP.Lib.ProofState) json "proofState"
    let profile? ← optionalField? (α := Beam.LSP.RunAt.Profile.Result) json "profile"
    pure {
      success
      basis?
      messages
      traces
      handle?
      proofState?
      profile?
    }

/-- Format a rounded tenth-of-a-millisecond tick count (e.g. `123` -> `"12.3"`). -/
def formatTenthsMs (ticks : Nat) : String :=
  -- Matches the JSON number `⟨ticks, 1⟩` the CLI emits: no trailing `.0` for whole milliseconds.
  if ticks % 10 == 0 then toString (ticks / 10) else s!"{ticks / 10}.{ticks % 10}"

structure ProjectedProfileRawSpan where
  index : Nat
  parent? : Option Nat := none
  thread : Nat
  startTenthsMs : Nat
  durationTenthsMs : Nat
  category : String
  tag : String
  range? : Option Lean.Lsp.Range := none
  label? : Option String := none
  deriving Inhabited

structure ProjectedProfileSummaryEntry where
  span : Nat
  category : String
  durationTenthsMs : Nat
  tag : String
  label? : Option String := none

structure ProjectedProfileChain where
  outer : ProjectedProfileSummaryEntry
  inner? : Option ProjectedProfileSummaryEntry := none

structure ProjectedProfile where
  elapsedTenthsMs : Nat
  initialThresholdMs : Nat
  topSpans : Array ProjectedProfileChain
  phaseSpans : Array ProjectedProfileSummaryEntry
  collapsedSpans : Nat
  omittedFromTop : Nat
  spans : Array ProjectedProfileRawSpan
  truncated : Bool

/-- Compute the shared profile projection used by both CLI JSON and MCP plain-text rendering. -/
def projectProfile (profile : Beam.LSP.RunAt.Profile.Result) : ProjectedProfile := Id.run do
  let selection := Beam.LSP.RunAt.Profile.select profile.spans
  let tenths := fun (ns : Nat) => (ns + 50_000) / 100_000
  let mut threads : Std.HashMap UInt64 Nat := {}
  let mut raw : Array ProjectedProfileRawSpan := #[]
  for (span, idx) in profile.spans.toList.zipIdx do
    let thread := threads.getD span.thread threads.size
    threads := threads.insert span.thread thread
    let start := tenths span.startNs
    let stop := tenths span.stopNs
    raw := raw.push {
      index := idx
      parent? := span.parent?
      thread
      startTenthsMs := start
      durationTenthsMs := stop - start
      category := span.category
      tag := span.tag
      range? := span.range?
      label? := span.label?
    }
  let mkEntry (index : Nat) (outerLabel? : Option String) : ProjectedProfileSummaryEntry :=
    let span := raw[index]!
    let label? :=
      match span.label? with
      | some label => if outerLabel? == some label then none else some label
      | none => none
    {
      span := index
      category := span.category
      durationTenthsMs := span.durationTenthsMs
      tag := span.tag
      label?
    }
  let topSpans := selection.top.map fun chain =>
    let outer := mkEntry chain.outer none
    let inner? :=
      if chain.inner == chain.outer then none
      else some (mkEntry chain.inner raw[chain.outer]!.label?)
    { outer, inner? }
  let phaseSpans := selection.phases.map fun idx => mkEntry idx none
  return {
    elapsedTenthsMs := tenths profile.elapsedNs
    initialThresholdMs := profile.initialThresholdMs
    topSpans
    phaseSpans
    collapsedSpans := selection.represented - selection.top.size
    omittedFromTop := profile.spans.size - selection.represented
    spans := raw
    truncated := profile.truncated
  }

private def profileSummaryEntryJson (entry : ProjectedProfileSummaryEntry) : Json :=
  let milliseconds := fun (ticks : Nat) => Json.num ⟨ticks, 1⟩
  Json.mkObj <|
    [("span", toJson entry.span), ("category", toJson entry.category),
     ("duration_ms", milliseconds entry.durationTenthsMs)] ++
    (if entry.tag.isEmpty then [] else [("tag", toJson entry.tag)]) ++
    (match entry.label? with | some label => [("label", toJson label)] | none => [])

private def profileJson (profile : Beam.LSP.RunAt.Profile.Result) : Json :=
  let projected := projectProfile profile
  let milliseconds := fun (ticks : Nat) => Json.num ⟨ticks, 1⟩
  let raw := projected.spans.map fun span => Json.mkObj <|
    [("category", toJson span.category), ("duration_ms", milliseconds span.durationTenthsMs)] ++
    (if span.tag.isEmpty then [] else [("tag", toJson span.tag)]) ++
    [("thread", toJson span.thread), ("start_ms", milliseconds span.startTenthsMs)] ++
    (match span.parent? with | some parent => [("parent", toJson parent)] | none => []) ++
    (match span.range? with | some range => [("range", publicRangeJson range)] | none => [])
  let chainEntry (chain : ProjectedProfileChain) : Json :=
    match chain.inner? with
    | none => profileSummaryEntryJson chain.outer
    | some inner =>
        (profileSummaryEntryJson chain.outer).setObjVal! "inner_span" (profileSummaryEntryJson inner)
  Json.mkObj [
    ("elapsed_ms", milliseconds projected.elapsedTenthsMs),
    ("initial_threshold_ms", toJson projected.initialThresholdMs),
    ("summary", Json.mkObj [
      ("top_spans", Json.arr <| projected.topSpans.map chainEntry),
      ("phase_spans", Json.arr <| projected.phaseSpans.map profileSummaryEntryJson),
      ("collapsed_spans", toJson projected.collapsedSpans),
      ("omitted_from_top", toJson projected.omittedFromTop)]),
    ("spans", Json.arr raw),
    ("truncated", toJson projected.truncated)
  ]

private def runAtResultJson (result : RunAtBrokerResult) : Json := Json.mkObj <|
  [("success", toJson result.success)] ++
  (match result.basis? with
  | some basis => [("basis", toJson basis)]
  | none => []) ++
  (if result.messages.isEmpty then [] else [("messages", Json.arr <| result.messages.map runAtMessageJson)]) ++
  (if result.traces.isEmpty then [] else [("traces", toJson result.traces)]) ++
  (match result.proofState? with
  | some proofState => [("proof_state", proofStateJson proofState)]
  | none => []) ++
  (match result.profile? with
  | some profile => [("profile", profileJson profile)]
  | none => []) ++
  (match result.handle? with
  | some handle => [("next_handle", toJson handle)]
  | none => [])

def diagnosticSeverityName : Option Lean.Lsp.DiagnosticSeverity → String
  | some .error => "error"
  | some .warning => "warning"
  | some .information => "information"
  | some .hint => "hint"
  | none => "unknown"

/-- Condense a diagnostic message to its first line plus an omitted-line count when multiline. -/
def compactDiagnosticMessage (message : String) : String :=
  match message.splitOn "\n" with
  | [] => ""
  | [single] => single
  | first :: rest =>
      let nonEmpty := rest.filter (fun l => !l.trimAscii.toString.isEmpty)
      if nonEmpty.isEmpty then first
      else
        let noun := if rest.length == 1 then "line" else "lines"
        s!"{first} ({rest.length} more {noun})"

/-- Project a broker diagnostic onto the compact transport-neutral diagnostic representation. -/
def diagnosticJson (diagnostic : Beam.Broker.StreamDiagnostic) (compact : Bool := false) : Json := Json.mkObj <|
  [
    ("path", toJson diagnostic.path),
    ("severity", toJson <| diagnosticSeverityName diagnostic.severity?),
    ("range", publicRangeJson diagnostic.range),
    ("message", toJson <| if compact then compactDiagnosticMessage diagnostic.message else diagnostic.message)
  ] ++
  (match diagnostic.declaration? with
  | some decl => [("declaration", toJson decl)]
  | none => []) ++
  (if diagnostic.completionBlocking then [("completion_blocking", toJson true)] else []) ++
  (match diagnostic.saveBlocking? with
  | some true => [("save_blocking", toJson true)]
  | _ => [])

private def blockingDiagnosticJson (diagnostic : Beam.Broker.SyncBlockingDiagnostic) (compact : Bool := false) : Json := Json.mkObj <|
  [
    ("range", publicRangeJson diagnostic.range),
    ("severity", toJson <| diagnosticSeverityName diagnostic.severity?),
    ("message", toJson <| if compact then compactDiagnosticMessage diagnostic.message else diagnostic.message)
  ] ++
  (match diagnostic.declaration? with
  | some decl => [("declaration", toJson decl)]
  | none => []) ++
  (if diagnostic.saveBlocking then [("save_blocking", toJson true)] else []) ++
  (if diagnostic.completionBlocking then [("completion_blocking", toJson true)] else [])

private def blockingMessageJson (message : Beam.Broker.SyncBlockingCommandMessage) : Json := Json.mkObj <|
  [("message", toJson message.message)] ++
  (if message.saveBlocking then [("save_blocking", toJson true)] else []) ++
  (if message.completionBlocking then [("completion_blocking", toJson true)] else [])

private def nonZeroCountField (name : String) (count : Nat) : List (String × Json) :=
  if count == 0 then [] else [(name, toJson count)]

private def diagnosticCountsJson? (counts : Beam.Broker.SyncDiagnosticCounts) : Option Json :=
  let fields :=
    nonZeroCountField "error" counts.error ++
    nonZeroCountField "warning" counts.warning ++
    nonZeroCountField "information" counts.information ++
    nonZeroCountField "hint" counts.hint ++
    nonZeroCountField "unknown" counts.unknown ++
    nonZeroCountField "total" counts.total
  if fields.isEmpty then none else some (Json.mkObj fields)

/-- Diagnostics shown beside readiness: the result's items minus those already listed as blocking.
Shared by CLI JSON and MCP text so both surfaces omit the same duplicates. -/
def syncVisibleItems (result : Beam.Broker.SyncFileResult) : Array Beam.Broker.StreamDiagnostic :=
  let isBlockingDuplicate (item : Beam.Broker.StreamDiagnostic) : Bool :=
    result.readiness.blockingDiagnostics.any fun bd =>
      bd.range == item.range && bd.message == item.message
  match result.diagnostics.items? with
  | some items => items.filter (!isBlockingDuplicate ·)
  | none => #[]

/-- The readiness reason both surfaces show; the default `ok` of a ready result is omitted. -/
def syncShownReason? (result : Beam.Broker.SyncFileResult) : Option String :=
  if result.readiness.saveReady && result.readiness.reason == "ok" then none
  else some result.readiness.reason

private def syncResultJson (result : Beam.Broker.SyncFileResult) : Json :=
  let dedupedItems := syncVisibleItems result
  let diagnosticFields :=
    (match diagnosticCountsJson? result.diagnostics.counts with
    | some counts => [("counts", counts)]
    | none => []) ++
    (if dedupedItems.isEmpty then [] else [("items", Json.arr <| dedupedItems.map (diagnosticJson · result.compact))])
  let readinessFields :=
    [("save_ready", toJson result.readiness.saveReady)] ++
    (syncShownReason? result).toList.map (("reason", toJson ·)) ++
    (if result.readiness.blockingErrorCount == 0 then []
      else [("blocking_error_count", toJson result.readiness.blockingErrorCount)]) ++
    (if result.readiness.blockingDiagnostics.isEmpty then []
      else [("blocking_diagnostics", Json.arr <| result.readiness.blockingDiagnostics.map (blockingDiagnosticJson · result.compact))]) ++
    (if result.readiness.blockingMessages.isEmpty then []
      else [("blocking_messages", Json.arr <| result.readiness.blockingMessages.map blockingMessageJson)])
  Json.mkObj <|
    [
      ("path", toJson result.path),
      ("version", toJson result.version)
    ] ++
    (if diagnosticFields.isEmpty then [] else [("diagnostics", Json.mkObj diagnosticFields)]) ++
    [("readiness", Json.mkObj readinessFields)]

private def saveResultJson (result : Beam.Broker.SaveOleanResult) : Json := Json.mkObj <|
  [
    ("path", toJson result.path),
    ("module", toJson result.module),
    ("version", toJson result.version),
    ("source_hash", toJson result.sourceHash),
    ("olean", toJson result.olean),
    ("ilean", toJson result.ilean),
    ("c", toJson result.c),
    ("trace", toJson result.trace)
  ] ++
  (match result.oleanServer? with
  | some path => [("olean_server", toJson path)]
  | none => []) ++
  (match result.oleanPrivate? with
  | some path => [("olean_private", toJson path)]
  | none => []) ++
  (match result.ir? with
  | some path => [("ir", toJson path)]
  | none => []) ++
  (match result.irSig? with
  | some path => [("ir_sig", toJson path)]
  | none => []) ++
  (match result.bc? with
  | some path => [("bc", toJson path)]
  | none => []) ++
  [("sync", syncResultJson result.sync)]

private def closeSaveResultJson (result : Beam.Broker.CloseSaveResult) : Json := Json.mkObj [
  ("closed", toJson result.closed),
  ("saved", saveResultJson result.saved)
]

def ErrorData.toJson : ErrorData → Json
  | .workerRecovery recovery originalData? =>
      Json.mkObj <|
        [("recovery", Lean.toJson recovery)] ++
          originalData?.toList.map (fun original => ("original_data", original))
  | .versionMismatch expectedVersion acceptedVersion currentVersion? uri? =>
      Json.mkObj <|
        [("reason", Lean.toJson "documentVersionMismatch"),
         ("expected_version", Lean.toJson expectedVersion),
         ("accepted_version", Lean.toJson acceptedVersion)] ++
        currentVersion?.toList.map (fun value => ("current_version", Lean.toJson value)) ++
        uri?.toList.map (fun value => ("uri", Lean.toJson value))
  | .documentState reason uri currentVersion? =>
      Json.mkObj <|
        [("reason", Lean.toJson reason), ("uri", Lean.toJson uri)] ++
          currentVersion?.toList.map (fun value => ("current_version", Lean.toJson value))
  | .textHashMismatch expectedHash actualHash uri =>
      Json.mkObj [
        ("expected_hash", Lean.toJson expectedHash),
        ("actual_hash", Lean.toJson actualHash),
        ("uri", Lean.toJson uri)
      ]
  | .syncError sync reason? =>
      Json.mkObj <| [("sync", syncResultJson sync)] ++
        match reason? with
        | some reason => [("reason", Lean.toJson reason), ("path", Lean.toJson sync.path)]
        | none => []
  | .saveSetup reason path =>
      Json.mkObj [("reason", Lean.toJson reason), ("path", Lean.toJson path)]
  | .saveImportsChanged sync path changed unresolved recovery =>
      Json.mkObj [
        ("sync", syncResultJson sync), ("path", Lean.toJson path),
        ("changed_imports", Lean.toJson changed), ("unresolved_imports", Lean.toJson unresolved),
        ("recovery_plan", Lean.toJson (recovery.map (·.toCliString)))
      ]
  | .savedDocumentChanged saved currentVersion? =>
      Json.mkObj <|
        [("reason", Lean.toJson "savedDocumentChanged"), ("closed", Lean.toJson false),
         ("saved", saveResultJson saved)] ++
        currentVersion?.toList.map (fun value => ("current_version", Lean.toJson value))
  | .savedFailure saved originalData? =>
      Json.mkObj <|
        [("saved", saveResultJson saved)] ++
          originalData?.toList.map (fun original => ("original_data", original))
  | .staleSync targetPath staleDirectDeps saveDeps completionBlockingDiagnostics recoveryPlan =>
      Json.mkObj [
        ("target_path", Lean.toJson targetPath),
        ("stale_direct_deps", Json.arr <| staleDirectDeps.map fun dep => Json.mkObj [
          ("module", Lean.toJson dep.module), ("path", Lean.toJson dep.path),
          ("needs_save", Lean.toJson dep.needsSave)
        ]),
        ("save_deps", Lean.toJson saveDeps),
        ("completion_blocking_diagnostics", Json.arr <| completionBlockingDiagnostics.map blockingDiagnosticJson),
        ("recovery_plan", Lean.toJson (recoveryPlan.map (·.toCliString)))
      ]
  | .cleanupFailure operation status error? processJob? temporaryDirectory? outputCapture? operationResponse? =>
      Json.mkObj <|
        [("reason", Lean.toJson "helperCleanupFailed"), ("operation", Lean.toJson operation),
          ("operation_outcome", Json.mkObj <|
            [("status", Lean.toJson status)] ++ error?.toList.map (fun value => ("error", value))),
          ("cleanup", Json.mkObj <|
            processJob?.toList.map (fun value => ("process_job", Lean.toJson value)) ++
            temporaryDirectory?.toList.map (fun value => ("temporary_directory", Lean.toJson value)) ++
            outputCapture?.toList.map (fun value => ("output_capture", Lean.toJson value)))] ++
          operationResponse?.toList.map (fun value => ("operation_response", value))
  | .unconfirmedOperation operationMayHaveCompleted =>
      Json.mkObj [("operation_may_have_completed", Lean.toJson operationMayHaveCompleted)]
  | .helperError errJson =>
      Json.mkObj [("helper_error", errJson)]
  | .observedResponse response =>
      Json.mkObj [("observed_response", Lean.toJson response)]
  | .projectionFailure detail originalData =>
      Json.mkObj [("projection_error", Lean.toJson detail), ("original_data", originalData)]
  | .control json => json
  | .opaque data =>
      if data == Json.null then Json.null else Json.mkObj [("original_data", data)]

/-- The public JSON form of an output error's data, derived from its single typed form. -/
def OutputError.data? (error : OutputError) : Option Json :=
  error.typedData?.map ErrorData.toJson

def OutputError.json (error : OutputError) : Json := Json.mkObj <|
  [("code", Lean.toJson error.code), ("message", Lean.toJson error.message)] ++
  (match error.data? with
  | some data => [("data", data)]
  | none => []) ++
  (match error.documentProgress? with
  | some progress => [("document_progress", Beam.Output.documentProgressJson progress)]
  | none => [])

private def projectWorkerRecoveryData (data : Json) : Except String ErrorData := do
  requireOnlyJsonFields "worker recovery data" #["recovery", "originalData"] data
  let recoveryJson ← data.getObjVal? "recovery"
  requireOnlyJsonFields "worker recovery" #["kind", "uri"] recoveryJson
  let recovery ← fromJson? (α := Beam.Broker.WorkerRecovery) recoveryJson
  unless toJson recovery == recoveryJson do throw "worker recovery fields do not match its kind"
  let originalData? ← optionalField? (α := Json) data "originalData"
  pure <| .workerRecovery recovery originalData?

private def projectVersionMismatchData (data : Json) : Except String ErrorData := do
  requireOnlyJsonFields "document version mismatch data"
    #["reason", "expectedVersion", "acceptedVersion", "currentVersion", "uri"] data
  let reason ← data.getObjValAs? String "reason"
  unless reason == "documentVersionMismatch" do throw "unrecognized version mismatch reason"
  let expectedVersion ← data.getObjValAs? Nat "expectedVersion"
  let acceptedVersion ← data.getObjValAs? Nat "acceptedVersion"
  let currentVersion? ← optionalField? (α := Nat) data "currentVersion"
  let uri? ← optionalField? (α := String) data "uri"
  pure <| .versionMismatch expectedVersion acceptedVersion currentVersion? uri?

private def projectDocumentStateData (data : Json) : Except String ErrorData := do
  requireOnlyJsonFields "document state error data" #["reason", "uri", "currentVersion"] data
  let reason ← data.getObjValAs? String "reason"
  unless ["documentClosing", "documentAdmissionExpired", "documentChanged"].contains reason do
    throw "unrecognized document state reason"
  let uri ← data.getObjValAs? String "uri"
  let currentVersion? ← optionalField? (α := Nat) data "currentVersion"
  if reason != "documentChanged" && currentVersion?.isSome then
    throw "document state version field does not match its reason"
  pure <| .documentState reason uri currentVersion?

private def projectTextHashMismatchData (data : Json) : Except String ErrorData := do
  requireOnlyJsonFields "document hash mismatch data" #["expectedHash", "actualHash", "uri"] data
  let expectedHash ← data.getObjValAs? Nat "expectedHash"
  let actualHash ← data.getObjValAs? Nat "actualHash"
  let uri ← data.getObjValAs? String "uri"
  pure <| .textHashMismatch expectedHash actualHash uri

private def projectSyncErrorData (data : Json) : Except String ErrorData := do
  requireOnlyJsonFields "sync error data" #["sync", "reason", "path"] data
  let sync ← data.getObjValAs? Beam.Broker.SyncFileResult "sync"
  let reason? ← optionalField? (α := String) data "reason"
  let path? ← optionalField? (α := String) data "path"
  match reason?, path? with
  | none, none => pure <| .syncError sync none
  | some reason, some path =>
      -- The owning error code identifies the receipt shape. Reason is producer-supplied
      -- explanation (including Lake setup refusals), not a second schema discriminator.
      unless path == sync.path do throw "sync error path does not match its sync result"
      pure <| .syncError sync (some reason)
  | _, _ => throw "sync error reason and path must appear together"

private def projectSaveSetupData (data : Json) : Except String ErrorData := do
  requireOnlyJsonFields "save setup error data" #["reason", "path"] data
  let reason ← data.getObjValAs? String "reason"
  let path ← data.getObjValAs? String "path"
  pure <| .saveSetup reason path

private def projectSaveImportsChangedData (data : Json) : Except String ErrorData := do
  requireOnlyJsonFields "save imports changed data"
    #["sync", "path", "changedImports", "unresolvedImports", "recoveryPlan"] data
  let sync ← data.getObjValAs? Beam.Broker.SyncFileResult "sync"
  let path ← data.getObjValAs? String "path"
  let changed ← data.getObjValAs? (Array String) "changedImports"
  let unresolved ← data.getObjValAs? (Array String) "unresolvedImports"
  let recovery ← data.getObjValAs? (Array Beam.Broker.RecoveryStep) "recoveryPlan"
  unless path == sync.path do throw "save imports path does not match its sync result"
  pure <| .saveImportsChanged sync path changed unresolved recovery

private def projectSavedDocumentChangedData (data : Json) : Except String ErrorData := do
  requireOnlyJsonFields "saved document changed data"
    #["reason", "closed", "saved", "currentVersion"] data
  let reason ← data.getObjValAs? String "reason"
  unless reason == "savedDocumentChanged" do throw "unrecognized save finalization reason"
  let closed ← data.getObjValAs? Bool "closed"
  unless !closed do throw "saved document changed data reports a closed document"
  let saved ← data.getObjValAs? Beam.Broker.SaveOleanResult "saved"
  let currentVersion? ← optionalField? (α := Nat) data "currentVersion"
  pure <| .savedDocumentChanged saved currentVersion?

private def projectSavedFailureData (data : Json) : Except String ErrorData := do
  requireOnlyJsonFields "save failure data" #["saved", "originalData"] data
  let saved ← data.getObjValAs? Beam.Broker.SaveOleanResult "saved"
  let originalData? ← optionalField? (α := Json) data "originalData"
  pure <| .savedFailure saved originalData?

private def projectStaleSyncData (data : Json) : Except String ErrorData := do
  requireOnlyJsonFields "stale sync data" #[
    "targetPath", "staleDirectDeps", "saveDeps", "completionBlockingDiagnostics", "recoveryPlan"
  ] data
  let targetPath ← data.getObjValAs? String "targetPath"
  let rawHints ← data.getObjValAs? (Array Json) "staleDirectDeps"
  let mut hints : Array StaleDirectDep := #[]
  for rawHint in rawHints do
    requireOnlyJsonFields "stale direct dependency" #["module", "path", "needsSave"] rawHint
    let moduleName ← rawHint.getObjValAs? String "module"
    let path ← rawHint.getObjValAs? String "path"
    let needsSave ← rawHint.getObjValAs? Bool "needsSave"
    hints := hints.push { module := moduleName, path, needsSave }
  let saveDeps ← data.getObjValAs? (Array String) "saveDeps"
  let diagnostics ← data.getObjValAs? (Array Beam.Broker.SyncBlockingDiagnostic)
    "completionBlockingDiagnostics"
  let recoveryPlan ← data.getObjValAs? (Array Beam.Broker.RecoveryStep) "recoveryPlan"
  pure <| .staleSync targetPath hints saveDeps diagnostics recoveryPlan

private def projectCleanupFailureData (data : Json) : Except String ErrorData := do
  requireOnlyJsonFields "helper cleanup failure data"
    #["reason", "operation", "operationOutcome", "cleanup", "operationResponse"] data
  let reason ← data.getObjValAs? String "reason"
  unless reason == "helperCleanupFailed" do throw "unrecognized helper failure reason"
  let operation ← data.getObjValAs? String "operation"
  let outcome ← data.getObjValAs? Json "operationOutcome"
  requireOnlyJsonFields "helper operation outcome" #["status", "error"] outcome
  let status ← outcome.getObjValAs? String "status"
  unless status == "succeeded" || status == "failed" do throw "invalid helper operation status"
  let error? ← optionalField? (α := Json) outcome "error"
  unless (status == "failed") == error?.isSome do throw "helper operation error does not match status"
  if let some rawError := error? then
    requireOnlyJsonFields "helper operation error" #["code", "message", "data"] rawError
    let _ ← fromJson? (α := Beam.Broker.Error) rawError
  let cleanup ← data.getObjValAs? Json "cleanup"
  requireOnlyJsonFields "helper cleanup details"
    #["processJob", "temporaryDirectory", "outputCapture"] cleanup
  let processJob? ← optionalField? (α := String) cleanup "processJob"
  let temporaryDirectory? ← optionalField? (α := String) cleanup "temporaryDirectory"
  let outputCapture? ← optionalField? (α := String) cleanup "outputCapture"
  unless processJob?.isSome || temporaryDirectory?.isSome || outputCapture?.isSome do
    throw "helper cleanup failure has no cleanup evidence"
  let operationResponse? ← optionalField? (α := Json) data "operationResponse"
  pure <| .cleanupFailure operation status error? processJob? temporaryDirectory? outputCapture? operationResponse?

private def projectUnconfirmedOperationData (data : Json) : Except String ErrorData := do
  requireOnlyJsonFields "unconfirmed operation data" #["operationMayHaveCompleted"] data
  let value ← fromJson? (α := Beam.Broker.UnconfirmedOperationData) data
  pure <| .unconfirmedOperation value.operationMayHaveCompleted

private def projectHelperErrorData (data : Json) : Except String ErrorData := do
  requireOnlyJsonFields "helper error wrapper" #["helperError"] data
  let helperError ← data.getObjVal? "helperError"
  requireOnlyJsonFields "helper error" #["code", "message", "data"] helperError
  let _ ← fromJson? (α := Beam.Broker.Error) helperError
  pure <| .helperError helperError

private def attemptErrorProjection (project : Json → Except String ErrorData) (data : Json) : Option ErrorData :=
  some <| match project data with
  | .ok projected => projected
  | .error detail => .projectionFailure detail data

private def isSaveOperation (operation : Operation) : Bool :=
  operation == .closeSave || operation == .broker .saveOlean

private def projectBrokerErrorData (operation : Operation) (code : String) (data : Json) : Option ErrorData :=
  let reason? := (data.getObjValAs? String "reason").toOption
  if code == "contentModified" then
    match reason? with
    | some "documentVersionMismatch" => attemptErrorProjection projectVersionMismatchData data
    | some "documentClosing" | some "documentAdmissionExpired" | some "documentChanged" =>
        attemptErrorProjection projectDocumentStateData data
    | some "savedDocumentChanged" =>
        if isSaveOperation operation then attemptErrorProjection projectSavedDocumentChangedData data
        else none
    | _ =>
        if isSaveOperation operation && (data.getObjVal? "saved").isOk then
          attemptErrorProjection projectSavedFailureData data
        else if (data.getObjVal? "expectedHash").isOk then
          attemptErrorProjection projectTextHashMismatchData data
        else none
  else if code == Beam.Broker.BrokerFailureCode.syncBarrierIncomplete.name &&
      (data.getObjVal? "targetPath").isOk then
    attemptErrorProjection projectStaleSyncData data
  else if code == "saveImportsChanged" then
    attemptErrorProjection projectSaveImportsChangedData data
  else if (code == "invalidParams" || code == "saveUnsupportedSetup") &&
      (data.getObjVal? "sync").isOk then
    attemptErrorProjection projectSyncErrorData data
  else if code == "saveUnsupportedSetup" then
    attemptErrorProjection projectSaveSetupData data
  else if (code == "workerExited" || code == "workerCrashed") &&
      (data.getObjVal? "recovery").isOk then
    attemptErrorProjection projectWorkerRecoveryData data
  else if code == "internalError" && (data.getObjVal? "reason").isOk then
    attemptErrorProjection projectCleanupFailureData data
  else if code == "internalError" && (data.getObjVal? "helperError").isOk then
    attemptErrorProjection projectHelperErrorData data
  else if isSaveOperation operation && (data.getObjVal? "saved").isOk then
    attemptErrorProjection projectSavedFailureData data
  else
    none

private structure ArgumentPreviewData where
  field : String
  preview : String
  omittedChars : Nat
  deriving FromJson

private def projectArgumentPreview (json : Json) : Except String Json := do
  requireOnlyJsonFields "argument preview" #["field", "preview", "omittedChars"] json
  let preview ← fromJson? (α := ArgumentPreviewData) json
  pure <| Json.mkObj [
    ("field", toJson preview.field),
    ("preview", toJson preview.preview),
    ("omitted_chars", toJson preview.omittedChars)
  ]

private def validateStringField (json : Json) : Except String Json := do
  let _ ← fromJson? (α := String) json
  pure json

private def validateControlDiagnostics (json : Json) : Except String Json := do
  match json with
  | .str _ => pure json
  | _ =>
      let _ ← fromJson? (α := Array String) json
      pure json

private def validateBoolField (json : Json) : Except String Json := do
  let _ ← fromJson? (α := Bool) json
  pure json

private def validateStringArray (json : Json) : Except String Json := do
  let _ ← fromJson? (α := Array String) json
  pure json

/-- CLI-owned codes with structured recovery metadata. Contract tests require representative
producer coverage for every entry; backend-only codes are not inferred from payload keys. -/
def controlErrorDataCodes : Array String := #[
  "invalidParams", "internalError", "setupError", "sessionRecoveryRequired", "sessionUnresponsive",
  "noLiveSession", "sessionShutdownUnconfirmed", "sessionInstallationMismatch",
  "requestCancelled", "brokerUnavailable"
]

private def controlCodeOwns (code field : String) : Bool :=
  match field with
  | "root" | "path" | "generation" | "detail" | "diagnostics" =>
      controlErrorDataCodes.contains code
  | "argument" => code == "invalidParams" || code == "internalError"
  | "remedyCommand" =>
      ["setupError", "sessionRecoveryRequired", "sessionUnresponsive", "noLiveSession",
        "sessionShutdownUnconfirmed", "sessionInstallationMismatch"].contains code
  | "descriptorPath" => code == "setupError" || code == "sessionRecoveryRequired"
  | "recoveryCommand" => code == "sessionShutdownUnconfirmed"
  | "installationRoot" =>
      ["setupError", "sessionShutdownUnconfirmed", "sessionInstallationMismatch"].contains code
  | "currentInstallationRoot" => code == "sessionInstallationMismatch"
  | "selectorPath" | "selectorText" | "leanCommand" | "retainedTargets" => code == "setupError"
  | "operationMayHaveCompleted" | "operationResponse" =>
      ["requestCancelled", "brokerUnavailable", "internalError"].contains code
  | "recordedConfigHash" | "requestedConfigHash" =>
      ["sessionUnresponsive", "sessionRecoveryRequired", "setupError", "noLiveSession"].contains code
  | "sessionDir" | "recoveryPrecondition" =>
      ["sessionUnresponsive", "sessionRecoveryRequired", "setupError", "noLiveSession",
        "sessionShutdownUnconfirmed", "sessionInstallationMismatch"].contains code
  | _ => false

private def projectControlErrorDataImpl (code : String) (data : Json) : Except String (Option Json) := do
  if !controlErrorDataCodes.contains code then return none
  let .obj fields := data | pure none
  let mut recognized := false
  let mut projected := []
  for (key, value) in fields.toList do
    let (publicKey, publicValue, isOwned) ← if !controlCodeOwns code key then
      throw s!"unrecognized {code} control error field '{key}'"
    else match key with
      | "root" | "path" | "generation" | "detail" =>
          (validateStringField value).map (fun projected => (key, projected, true))
      | "diagnostics" =>
          (validateControlDiagnostics value).map (fun projected => (key, projected, true))
      | "argument" => (projectArgumentPreview value).map (fun projected => ("argument", projected, true))
      | "remedyCommand" =>
          (fromJson? (α := Beam.CommandInvocation) value).map fun command =>
            ("remedy_command", toJson command, true)
      | "descriptorPath" =>
          (validateStringField value).map (fun projected => ("descriptor_path", projected, true))
      | "recoveryCommand" =>
          (fromJson? (α := Beam.CommandInvocation) value).map fun command =>
            ("recovery_command", toJson command, true)
      | "installationRoot" =>
          (validateStringField value).map (fun projected => ("installation_root", projected, true))
      | "currentInstallationRoot" =>
          (validateStringField value).map (fun projected => ("current_installation_root", projected, true))
      | "selectorPath" =>
          (validateStringField value).map (fun projected => ("selector_path", projected, true))
      | "selectorText" =>
          (validateStringField value).map (fun projected => ("selector_text", projected, true))
      | "leanCommand" =>
          (validateStringField value).map (fun projected => ("lean_command", projected, true))
      | "retainedTargets" =>
          (validateStringArray value).map (fun projected => ("retained_targets", projected, true))
      | "operationMayHaveCompleted" =>
          (validateBoolField value).map (fun projected => ("operation_may_have_completed", projected, true))
      | "operationResponse" => pure ("operation_response", value, true)
      | "sessionDir" => (validateStringField value).map (fun projected => ("session_dir", projected, true))
      | "recoveryPrecondition" =>
          (validateStringField value).map (fun projected => ("recovery_precondition", projected, true))
      | "recordedConfigHash" =>
          (validateStringField value).map (fun projected => ("recorded_config_hash", projected, true))
      | "requestedConfigHash" =>
          (validateStringField value).map (fun projected => ("requested_config_hash", projected, true))
      | _ => pure (key, value, false)
    recognized := recognized || isOwned
    projected := projected ++ [(publicKey, publicValue)]
  pure <| if recognized then some <| Json.mkObj projected else none

private def projectControlErrorData (code : String) (data : Json) : Option ErrorData :=
  match projectControlErrorDataImpl code data with
  | .ok (some projected) => some <| .control projected
  | .ok none => none
  | .error detail => some <| .projectionFailure detail data

/-- Present one operation failure's recognized Beam-owned data fields as the shared public shape. -/
def OutputError.fromOperationFailure (operation : Operation)
    (failure : Beam.Broker.ResponseFailure) : OutputError :=
  let projectData (data : Json) : ErrorData :=
    if failure.error.code == "internalError" && (data.getObjVal? "operationMayHaveCompleted").isOk then
      (attemptErrorProjection projectUnconfirmedOperationData data).getD (.opaque data)
    else
      (projectBrokerErrorData operation failure.error.code data).getD (.opaque data)
  let typedData? := failure.error.data?.map projectData
  {
    code := failure.error.code
    message := failure.error.message
    typedData?
    documentProgress? := failure.fileProgress?
  }

/-- Present known CLI/control error metadata; unknown or malformed data stays opaque as evidence.
Call this only at a control-error boundary; operation failures use their typed operation contract. -/
def OutputError.fromControlFailure (failure : Beam.Broker.ResponseFailure) : OutputError :=
  let projectData (data : Json) : ErrorData :=
    match projectBrokerErrorData .opaque failure.error.code data with
    | some projected => projected
    | none => (projectControlErrorData failure.error.code data).getD (.opaque data)
  let typedData? := failure.error.data?.map projectData
  {
    code := failure.error.code
    message := failure.error.message
    typedData?
    documentProgress? := failure.fileProgress?
  }

/-- A filesystem path shown relative to the workspace root when it lies inside it. The MCP text
renderer applies this to every path it shows; CLI JSON keeps artifact paths and error URIs as the
broker reports them, because scripts consume those values directly. -/
def displayPath (workspaceRoot? : Option System.FilePath) (path : String) : String :=
  match workspaceRoot? with
  | some root => Beam.pathRelativeToRootOrSelf root (System.FilePath.mk path)
  | none => path

/-- A `file://` URI as a workspace-relative path (see `displayPath`); other URIs are unchanged. -/
def normalizeLspUri (workspaceRoot? : Option System.FilePath) (uri : String) : String :=
  match System.Uri.fileUriToPath? uri with
  | some path =>
      match workspaceRoot? with
      | some root => Beam.pathRelativeToRootOrSelf root path
      | none => path.toString
  | none => uri

/-- Whether two LSP URIs name the same file, tolerating spelling differences such as escaping. -/
private def sameDocumentUri (a b : Lean.Lsp.DocumentUri) : Bool :=
  a == b ||
    match System.Uri.fileUriToPath? a, System.Uri.fileUriToPath? b with
    | some pa, some pb => pa.normalize == pb.normalize
    | _, _ => false

private def textEditEntryJson (edit : TextEditEntry) : Json := Json.mkObj <|
  (match edit.path? with
  | some path => [("path", toJson path)]
  | none => []) ++
  [
    ("range", publicRangeJson edit.range),
    ("new_text", toJson edit.newText)
  ]

private def resourceOpEntryJson : ResourceOpEntry → Json
  | .create path options? => Json.mkObj <|
      [("kind", toJson "create"), ("path", toJson path)] ++ options?.toList.map (("options", toJson ·))
  | .rename oldPath newPath options? => Json.mkObj <|
      [("kind", toJson "rename"), ("old_path", toJson oldPath), ("new_path", toJson newPath)] ++
        options?.toList.map (("options", toJson ·))
  | .delete path options? => Json.mkObj <|
      [("kind", toJson "delete"), ("path", toJson path)] ++ options?.toList.map (("options", toJson ·))

/--
Flatten a code action's workspace edit into typed text edits and file operations. An edit names its
`path?` only when it targets a file other than `documentUri`, the document the todo result belongs to.
-/
def workspaceEditEditsAndOps
    (workspaceRoot? : Option System.FilePath)
    (documentUri : Lean.Lsp.DocumentUri)
    (edit : Lean.Lsp.WorkspaceEdit) : Array TextEditEntry × Array ResourceOpEntry := Id.run do
  let mkEdit (uri : Lean.Lsp.DocumentUri) (item : Lean.Lsp.TextEdit) : TextEditEntry :=
    let path? := if sameDocumentUri uri documentUri then none else some (normalizeLspUri workspaceRoot? uri)
    { path?, range := item.range, newText := item.newText }
  let mut edits : Array TextEditEntry := #[]
  let mut resourceOps : Array ResourceOpEntry := #[]
  if let some changes := edit.changes? then
    for (uri, batch) in changes.toList do
      let batch : Array Lean.Lsp.TextEdit := batch
      for item in batch do
        edits := edits.push (mkEdit uri item)
  if let some docChanges := edit.documentChanges? then
    for change in docChanges do
      match change with
      | .edit docEdit =>
          let batch : Array Lean.Lsp.TextEdit := docEdit.edits
          for item in batch do
            edits := edits.push (mkEdit docEdit.textDocument.uri item)
      | .create op =>
          resourceOps := resourceOps.push <| .create (normalizeLspUri workspaceRoot? op.uri) op.options?
      | .rename op =>
          resourceOps := resourceOps.push <|
            .rename (normalizeLspUri workspaceRoot? op.oldUri) (normalizeLspUri workspaceRoot? op.newUri)
              op.options?
      | .delete op =>
          resourceOps := resourceOps.push <| .delete (normalizeLspUri workspaceRoot? op.uri) op.options?
  return (edits, resourceOps)

def compactCodeAction
    (workspaceRoot? : Option System.FilePath)
    (documentUri : Lean.Lsp.DocumentUri)
    (action : Lean.Lsp.CodeAction) : CompactCodeAction :=
  let (edits, resourceOps) :=
    match action.edit? with
    | some edit => workspaceEditEditsAndOps workspaceRoot? documentUri edit
    | none => (#[], #[])
  let unresolved := action.edit?.isNone && action.data?.isSome
  { title := action.title, unresolved, edits, resourceOps }

private def compactCodeActionJson
    (workspaceRoot? : Option System.FilePath)
    (documentUri : Lean.Lsp.DocumentUri)
    (action : Lean.Lsp.CodeAction) : Json :=
  let compact := compactCodeAction workspaceRoot? documentUri action
  Json.mkObj <|
    [("title", toJson compact.title)] ++
    (if compact.unresolved then [("resolved", toJson false)] else []) ++
    (if compact.edits.isEmpty then [] else [("edits", Json.arr <| compact.edits.map textEditEntryJson)]) ++
    (if compact.resourceOps.isEmpty then [] else [("resource_ops", Json.arr <| compact.resourceOps.map resourceOpEntryJson)])

private def todoItemJson
    (workspaceRoot? : Option System.FilePath)
    (documentUri : Lean.Lsp.DocumentUri)
    (item : Beam.LSP.Todo.TodoItem) : Json := Json.mkObj <|
  [
    ("kind", toJson item.kind),
    ("range", publicRangeJson item.range)
  ] ++
  (match item.runAtPosition? with
  | some position => [("run_at_position", publicPositionJson position)]
  | none => []) ++
  (match item.message? with
  | some message => [("message", toJson message)]
  | none => []) ++
  (match item.severity? with
  | some severity => [("severity", toJson <| diagnosticSeverityName (some severity))]
  | none => []) ++
  (match item.codeAction? with
  | some codeAction => [("code_action", compactCodeActionJson workspaceRoot? documentUri codeAction)]
  | none => []) ++
  (match item.proofState? with
  | some proofState => [("proof_state", proofStateJson proofState)]
  | none => [])

private def todoResultJson
    (workspaceRoot? : Option System.FilePath)
    (result : Beam.LSP.Todo.TodoResult) : Json := Json.mkObj [
  ("version", toJson result.version),
  ("range", publicRangeJson result.range),
  ("items", Json.arr <| result.items.map (todoItemJson workspaceRoot? result.uri))
]

private def searchHitJson (hit : Beam.LSP.Search.SearchHit) : Json := Json.mkObj <|
  [
    ("name", toJson hit.name),
    ("kind", toJson hit.kind),
    ("type", toJson hit.type)
  ] ++
  (match hit.module? with
  | some m => [("module", toJson m)]
  | none => []) ++
  (match hit.doc? with
  | some d => [("doc", toJson d)]
  | none => [])

private def searchResultJson (result : Beam.LSP.Search.Result) : Json := Json.mkObj <|
  [
    ("hits", Json.arr <| result.hits.map searchHitJson),
    ("total_matches", toJson result.totalMatches)
  ] ++
  (if result.truncated then [("truncated", toJson true)] else [])

/--
Map only the Beam-owned fields in its stats result. Nested operation names and arbitrary values are
protocol-owned and kept intact; the structures are decoded above this point by their producer.
-/
private def statsFields : List (String × String) := [
  ("uptimeMs", "uptime_ms"), ("daemonIdentity", "daemon_identity"),
  ("daemonId", "daemon_id"), ("configHash", "config_hash"),
  ("openDocCount", "open_doc_count"),
  ("sessionStarts", "session_starts"), ("sessionRestarts", "session_restarts"),
  ("requestCount", "request_count"), ("successCount", "success_count"),
  ("errorCount", "error_count"), ("cancelledCount", "cancelled_count"),
  ("workerExitedCount", "worker_exited_count"), ("invalidParamsCount", "invalid_params_count"),
  ("avgLatencyMs", "avg_latency_ms"), ("maxLatencyMs", "max_latency_ms"),
  ("lastLatencyMs", "last_latency_ms")
]

private def renameFields (json : Json) (renames : List (String × String)) : Json :=
  match json with
  | .obj fields => Json.mkObj <| fields.toList.map fun (key, value) =>
      ((renames.find? fun (sourceName, _) => sourceName == key).map Prod.snd |>.getD key, value)
  | _ => json

private def outputObject (label : String) (allowed : Array String) (json : Json) :
    Except OutputError Json := do
  match json with
  | .obj _ => pure ()
  | _ => throw <| OutputError.invalidResult s!"{label} must be an object"
  (Beam.requireOnlyJsonFields label allowed json).mapError OutputError.invalidResult
  pure json

private def outputField (α : Type) [FromJson α] (label : String) (json : Json) (name : String) :
    Except OutputError α :=
  (json.getObjValAs? α name).mapError fun error =>
    OutputError.invalidResult s!"invalid {label} field '{name}': {error}"

private def statsOperationEntry (json : Json) : Except OutputError Json := do
  let names := #["count", "successCount", "errorCount", "cancelledCount",
    "workerExitedCount", "invalidParamsCount", "avgLatencyMs", "maxLatencyMs",
    "lastLatencyMs"]
  let json ← outputObject "operation stats" names json
  for name in names do
    let _ ← outputField Nat "operation stats" json name
  pure <| renameFields json statsFields

private def statsMetrics (json : Json) : Except OutputError Json := do
  let names := #["sessionStarts", "sessionRestarts", "requestCount", "successCount",
    "errorCount", "cancelledCount", "workerExitedCount", "invalidParamsCount", "ops"]
  let json ← outputObject "workspace metrics" names json
  for name in names.filter (· != "ops") do
    let _ ← outputField Nat "workspace metrics" json name
  let operations ← outputField Json "workspace metrics" json "ops"
  let .obj operations := operations
    | throw <| OutputError.invalidResult "workspace metrics 'ops' must be an object"
  let mut entries := []
  for (name, stats) in operations.toList do
    entries := entries ++ [(name, ← statsOperationEntry stats)]
  pure <| (renameFields json statsFields).setObjVal! "ops" (Json.mkObj entries)

private def statsSession (json : Json) : Except OutputError Json := do
  let json ← outputObject "session stats" #["active", "epoch", "openDocCount"] json
  let active ← outputField Bool "session stats" json "active"
  if active then
    let epoch ← outputField Nat "session stats" json "epoch"
    let openDocCount ← outputField Nat "session stats" json "openDocCount"
    pure <| Json.mkObj [
      ("active", toJson true),
      ("epoch", toJson epoch),
      ("open_doc_count", toJson openDocCount)
    ]
  else
    match json.getObjVal? "epoch", json.getObjVal? "openDocCount" with
    | .error _, .error _ => pure <| Json.mkObj [("active", toJson false)]
    | _, _ => throw <| OutputError.invalidResult "inactive session stats must omit 'epoch' and 'openDocCount'"

private def statsWorkspaceFields (json : Json) (isScoped : Bool) : Except OutputError Json := do
  let names := if isScoped then
    #["id", "root", "session", "metrics", "uptimeMs", "daemonIdentity"]
  else
    #["id", "root", "session", "metrics"]
  let json ← outputObject "workspace stats" names json
  let _ ← outputField String "workspace stats" json "id"
  let _ ← outputField String "workspace stats" json "root"
  let session ← outputField Json "workspace stats" json "session"
  let metrics ← outputField Json "workspace stats" json "metrics"
  if isScoped then
    let _ ← outputField Nat "workspace stats" json "uptimeMs"
  let session ← statsSession session
  let metrics ← statsMetrics metrics
  let mut json := renameFields json statsFields
  json := json.setObjVal! "session" session |>.setObjVal! "metrics" metrics
  if let .ok identity := json.getObjVal? "daemon_identity" then
    let identity ← outputObject "daemon identity" #["daemonId", "configHash"] identity
    let _ ← outputField String "daemon identity" identity "daemonId"
    let _ ← outputField String "daemon identity" identity "configHash"
    json := json.setObjVal! "daemon_identity" <| renameFields identity
      [("daemonId", "daemon_id"), ("configHash", "config_hash")]
  pure json

private def globalStatsResultJson (json : Json) : Except OutputError Json := do
  let json ← outputObject "stats" #["uptimeMs", "workspaces", "daemonIdentity"] json
  let _ ← outputField Nat "stats" json "uptimeMs"
  let workspaces ← outputField Json "stats" json "workspaces"
  let .obj workspaces := workspaces
    | throw <| OutputError.invalidResult "stats 'workspaces' must be an object"
  let mut entries := []
  for (name, workspace) in workspaces.toList do
    entries := entries ++ [(name, ← statsWorkspaceFields workspace false)]
  let mut json := renameFields json statsFields
  json := json.setObjVal! "workspaces" (Json.mkObj entries)
  if let .ok identity := json.getObjVal? "daemon_identity" then
    let identity ← outputObject "daemon identity" #["daemonId", "configHash"] identity
    let _ ← outputField String "daemon identity" identity "daemonId"
    let _ ← outputField String "daemon identity" identity "configHash"
    json := json.setObjVal! "daemon_identity" <| renameFields identity
      [("daemonId", "daemon_id"), ("configHash", "config_hash")]
  pure json

private def diskStatus : Json → Except OutputError Json
  | .str "matchesTracked" => pure <| toJson "matches_tracked"
  | .str "differsFromTracked" => pure <| toJson "differs_from_tracked"
  | .str "missing" => pure <| toJson "missing"
  | .str "unknown" => pure <| toJson "unknown"
  | _ => throw <| OutputError.invalidResult "open-doc disk status is invalid"

private def openDocsFile (json : Json) : Except OutputError Json := do
  let names := #["uri", "version", "diskStatus", "checkpointed", "path", "fileProgress", "workerError"]
  let json ← outputObject "open-doc file" names json
  let _ ← outputField String "open-doc file" json "uri"
  let _ ← outputField Nat "open-doc file" json "version"
  let status ← outputField Json "open-doc file" json "diskStatus"
  let status ← diskStatus status
  let _ ← outputField Bool "open-doc file" json "checkpointed"
  let mut fields := [
    ("uri", ← outputField Json "open-doc file" json "uri"),
    ("version", toJson (← outputField Nat "open-doc file" json "version")),
    ("disk_status", status),
    ("checkpointed", toJson (← outputField Bool "open-doc file" json "checkpointed"))
  ]
  if let .ok path := json.getObjVal? "path" then
    let path ← fromJson? (α := String) path |>.mapError fun error =>
      OutputError.invalidResult s!"invalid open-doc file field 'path': {error}"
    fields := fields ++ [("path", toJson path)]
  if let .ok progress := json.getObjVal? "fileProgress" then
    let progress ← fromJson? (α := Beam.Broker.SyncFileProgress) progress |>.mapError fun error =>
      OutputError.invalidResult s!"invalid open-doc file field 'fileProgress': {error}"
    fields := fields ++ [("document_progress", Beam.Output.documentProgressJson progress)]
  if let .ok error := json.getObjVal? "workerError" then
    fields := fields ++ [("worker_error", error)]
  pure <| Json.mkObj fields

private def openDocsSession (json : Json) : Except OutputError Json := do
  let json ← outputObject "open-doc session" #["active", "files"] json
  let active ← outputField Bool "open-doc session" json "active"
  let files ← outputField Json "open-doc session" json "files"
  let .arr files := files
    | throw <| OutputError.invalidResult "open-doc session 'files' must be an array"
  let mut projected := #[]
  for file in files do
    projected := projected.push (← openDocsFile file)
  pure <| Json.mkObj [("active", toJson active), ("files", Json.arr projected)]

private def openDocsWorkspace (json : Json) : Except OutputError Json := do
  let json ← outputObject "open-doc workspace" #["root", "session", "workspace_id"] json
  let root ← outputField String "open-doc workspace" json "root"
  let session ← outputField Json "open-doc workspace" json "session"
  let session ← openDocsSession session
  let mut fields := [("root", toJson root), ("session", session)]
  if let .ok workspaceId := json.getObjVal? "workspace_id" then
    let workspaceId ← fromJson? (α := String) workspaceId |>.mapError fun error =>
      OutputError.invalidResult s!"invalid open-doc workspace field 'workspace_id': {error}"
    fields := fields ++ [("workspace_id", toJson workspaceId)]
  pure <| Json.mkObj fields

private def globalOpenDocsResultJson (json : Json) : Except OutputError Json := do
  let json ← outputObject "open-docs" #["workspaces"] json
  let workspaces ← outputField Json "open-docs" json "workspaces"
  let .obj workspaces := workspaces
    | throw <| OutputError.invalidResult "open-docs 'workspaces' must be an object"
  let mut entries := []
  for (name, workspace) in workspaces.toList do
    entries := entries ++ [(name, ← openDocsWorkspace workspace)]
  pure <| Json.mkObj [("workspaces", Json.mkObj entries)]

/-- The LSP definition result forms: `null`, one `Location`, `Location[]`, or `LocationLink[]`. -/
private def decodeDefinitionTargets (json : Json) :
    Except String (Array (Lean.Lsp.DocumentUri × Lean.Lsp.Range)) := do
  if json.isNull then
    return #[]
  if let .ok (location : Lean.Lsp.Location) := fromJson? json then
    return #[(location.uri, location.range)]
  if let .ok (locations : Array Lean.Lsp.Location) := fromJson? json then
    return locations.map fun location => (location.uri, location.range)
  match fromJson? (α := Array Lean.Lsp.LocationLink) json with
  | .ok links => return links.map fun link => (link.targetUri, link.targetSelectionRange)
  | .error error => throw s!"expected null, Location, Location[], or LocationLink[]: {error}"

/-- Lean answers hover with `null` or one `Hover` whose contents are Markdown. -/
private def hoverResultJson (hover? : Option Lean.Lsp.Hover) : Json :=
  match hover? with
  | none => Json.mkObj [("contents", Json.null)]
  | some hover =>
      Json.mkObj <|
        [("contents", toJson hover.contents.value)] ++
        hover.range?.toList.map (("range", publicRangeJson ·))

def LocationEntry.toJson (loc : LocationEntry) : Json :=
  Json.mkObj [("path", Lean.toJson loc.path), ("range", publicRangeJson loc.range)]

/-- Typed projected broker payload shared by CLI JSON serialization and MCP plain-text rendering. -/
inductive ProjectedPayload where
  | sync (result : Beam.Broker.SyncFileResult)
  | save (result : Beam.Broker.SaveOleanResult)
  | closeSave (result : Beam.Broker.CloseSaveResult)
  | runAt (result : RunAtBrokerResult)
  | goals (proofState : Beam.LSP.Lib.ProofState)
  | todo (result : Beam.LSP.Todo.TodoResult)
  | search (result : Beam.LSP.Search.Result)
  | hover (hover? : Option Lean.Lsp.Hover)
  | definition (locations : Array LocationEntry)
  | references (locations : Array LocationEntry) (total : Nat) (truncated : Bool)
  | close (closed : Bool)
  | opaque (json : Json)

def ProjectedPayload.embeddedVersion? : ProjectedPayload → Option Nat
  | .sync result => some result.version
  | .save result => some result.version
  | .todo result => some result.version
  | .opaque json => (json.getObjValAs? Nat "version").toOption
  | _ => none

/-- Serialize a payload; `workspaceRoot?` makes code-action edit paths workspace-relative. -/
def ProjectedPayload.toJson (workspaceRoot? : Option System.FilePath := none) : ProjectedPayload → Json
  | .sync result => syncResultJson result
  | .save result => saveResultJson result
  | .closeSave result => closeSaveResultJson result
  | .runAt result => runAtResultJson result
  | .goals proofState => proofStateJson proofState
  | .todo result => todoResultJson workspaceRoot? result
  | .search result => searchResultJson result
  | .hover hover? => hoverResultJson hover?
  | .definition locations =>
      Json.mkObj [("locations", Json.arr <| locations.map LocationEntry.toJson)]
  | .references locations total truncated =>
      Json.mkObj <|
        [("locations", Json.arr <| locations.map LocationEntry.toJson)] ++
        (if truncated then [("total", Lean.toJson total), ("truncated", Lean.toJson true)] else [])
  | .close closed => Json.mkObj [("closed", Lean.toJson closed)]
  | .opaque json => json

/-- Typed projected broker response carrying its payload, optional version, and incomplete progress. -/
structure ProjectedResponse where
  payload : ProjectedPayload
  documentVersion? : Option Nat := none
  documentProgress? : Option Beam.Broker.SyncFileProgress := none
  workspaceRoot? : Option System.FilePath := none

def ProjectedResponse.version? (resp : ProjectedResponse) : Option Nat :=
  resp.documentVersion? <|> resp.payload.embeddedVersion?

def ProjectedResponse.toJson (resp : ProjectedResponse) : Json :=
  let projected := match resp.payload.toJson resp.workspaceRoot? with
    | obj@(.obj _) => obj
    | other => Json.mkObj [("value", other)]
  let projected := match resp.documentVersion? with
    | some version =>
        if (projected.getObjValAs? Nat "version").isOk then projected
        else projected.setObjVal! "version" (Lean.toJson version)
    | none => projected
  match resp.documentProgress? with
  | some progress => projected.setObjVal! "document_progress" (Beam.Output.documentProgressJson progress)
  | none => projected

private def decodeTyped [FromJson α] (op : String) (json : Json) (wrap : α → ProjectedPayload) :
    Except OutputError ProjectedPayload := do
  match fromJson? json with
  | .ok result => pure <| wrap result
  | .error error => throw <| OutputError.invalidResult s!"{op} result is invalid: {error}"

private def decodeClosePayload (json : Json) : Except OutputError ProjectedPayload := do
  requireOnlyJsonFields "close" #["closed"] json |>.mapError OutputError.invalidResult
  match json.getObjValAs? Bool "closed" with
  | .ok closed => pure <| .close closed
  | .error error => throw <| OutputError.invalidResult s!"close result is invalid: {error}"

/-- Project one broker result into a typed payload shared by CLI JSON and MCP text rendering. -/
def projectResultTyped
    (operation : Operation)
    (json : Json)
    (workspaceRoot? : Option System.FilePath := none) : Except OutputError ProjectedPayload := do
  match operation with
  | .opaque => pure <| .opaque json
  | .globalStats => .opaque <$> globalStatsResultJson json
  | .workspaceStats => .opaque <$> statsWorkspaceFields json true
  | .globalOpenDocs => .opaque <$> globalOpenDocsResultJson json
  | .workspaceOpenDocs => .opaque <$> openDocsWorkspace json
  | .closeSave => decodeTyped "close-save" json .closeSave
  | .broker op =>
    match op with
    | .runAt | .runWith => decodeTyped "runAt" json .runAt
    | .todo => decodeTyped "todo" json .todo
    | .search => decodeTyped "search" json .search
    | .codeActionResolve =>
        decodeTyped (α := Beam.Broker.CodeActionResolveResult) "code action resolve" json fun result =>
          .opaque <| Json.mkObj [("version", toJson result.version), ("code_action", toJson result.codeAction)]
    | .syncFile | .refreshFile => decodeTyped "sync" json .sync
    | .saveOlean => decodeTyped "save" json .save
    | .goals => decodeTyped "goals" json .goals
    | .hover => decodeTyped "hover" json .hover
    | .definition =>
        match decodeDefinitionTargets json with
        | .ok targets =>
            pure <| .definition <| targets.map fun (uri, range) =>
              { path := normalizeLspUri workspaceRoot? uri, range }
        | .error error => throw <| OutputError.invalidResult s!"definition result is invalid: {error}"
    | .references =>
        decodeTyped (α := Beam.Broker.ReferencesResult) "references" json fun result =>
          .references
            (result.locations.map fun loc => { path := normalizeLspUri workspaceRoot? loc.uri, range := loc.range })
            result.total
            result.truncated
    | .close => decodeClosePayload json
    | .stats | .openDocs => throw <| OutputError.invalidResult "result operation requires explicit workspace scope"
    | .ensure | .cancel | .updateFile | .signatureHelp
    | .documentSymbols | .workspaceSymbols | .release | .initWorkspace
    | .listWorkspaces | .dropWorkspace | .shutdown => pure <| .opaque json

/-- Project one broker result into the shared CLI JSON shape. -/
def projectResult
    (operation : Operation)
    (json : Json)
    (workspaceRoot? : Option System.FilePath := none) : Except OutputError Json :=
  (projectResultTyped operation json workspaceRoot?).map (ProjectedPayload.toJson workspaceRoot?)

/--
Project a typed broker response into a typed `ProjectedResponse`. Incomplete diagnostic progress is
preserved at this boundary for both CLI and MCP; completed progress (`done = true`) is omitted to
save tokens.
-/
def projectResponseTyped
    (operation : Operation)
    (response : Beam.Broker.Response)
    (workspaceRoot? : Option System.FilePath := none) :
    Except OutputError ProjectedResponse := do
  match response with
  | .errorResult failure => throw <| OutputError.fromOperationFailure operation failure
  | .successResult result progress? documentVersion? =>
      let payload ← match projectResultTyped operation result workspaceRoot? with
        | .ok payload => pure payload
        | .error error =>
            let observed := ErrorData.observedResponse response
            throw { error with
              typedData? := some observed
              documentProgress? := progress? }
      match documentVersion?, payload.embeddedVersion? with
      | some version, some existing =>
          if existing != version then
            let observed := ErrorData.observedResponse response
            throw {
              code := "invalidResult"
              message := s!"response document version {version} disagrees with result version {existing}"
              typedData? := some observed
              documentProgress? := progress?
            }
      | _, _ => pure ()
      let incompleteProgress? :=
        match progress? with
        | some progress => if progress.done then none else some progress
        | none => none
      pure {
        payload
        documentVersion?
        documentProgress? := incompleteProgress?
        workspaceRoot?
      }

/--
Project a typed broker response into the shared CLI JSON shape.
-/
def projectResponse
    (operation : Operation)
    (response : Beam.Broker.Response)
    (workspaceRoot? : Option System.FilePath := none) :
    Except OutputError Json :=
  (projectResponseTyped operation response workspaceRoot?).map ProjectedResponse.toJson

end Beam.Output
