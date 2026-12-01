/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.JsonPretty
import Beam.Output
import Beam.Version
import Beam.LSP.Lib.Position
import Beam.Lean.Operation

open Lean

namespace Beam.Mcp

private def indentBlock (spaces : Nat) (text : String) : String :=
  let prefixStr := String.ofList (List.replicate spaces ' ')
  String.intercalate "\n" <| (text.splitOn "\n").map fun line =>
    if line.isEmpty then "" else prefixStr ++ line

/-- RFC 4180 / JSON quoting for a TSV cell only when it contains raw tab/CR/LF or starts with `"`. -/
def tsvCell (s : String) : String :=
  if s.any (fun c => c == '\t' || c == '\n' || c == '\r') || s.startsWith "\"" then
    (toJson s).compress
  else
    s

private def tsvRow (cells : List String) : String :=
  String.intercalate "\t" (cells.map tsvCell)

private def formatPosition (pos : Lean.Lsp.Position) : String :=
  Beam.LSP.Lib.PublicPosition.format pos

private def formatRange (range : Lean.Lsp.Range) : String :=
  Beam.LSP.Lib.PublicPosition.formatRange range

/-- A result count header, plus `truncated: true` only when fewer rows are shown than matched. -/
private def formatCount (key : String) (shown total : Nat) : List String :=
  [s!"{key}: {total}"] ++ (if shown < total then ["truncated: true"] else [])

private def formatProgressLine (progress : Beam.Broker.SyncFileProgress) : String :=
  let rangePart :=
    match progress.rangeStartLine?, progress.rangeEndLine? with
    | some s, some e => s!", range={s}..{e}"
    | none, some e => s!", range=..{e}"
    | some s, none => s!", range={s}.."
    | none, none => ""
  s!"progress: incomplete (updates={progress.updates}{rangePart})"

private def formatOptionalProgress (progress? : Option Beam.Broker.SyncFileProgress) : List String :=
  match progress? with
  | some progress => if progress.done then [] else [formatProgressLine progress]
  | none => []

private def joinSections (header : List String) (sections : List String) : String :=
  let headerText := String.intercalate "\n" header
  match sections with
  | [] => headerText
  | _ =>
      let body := String.intercalate "\n\n" sections
      if headerText.isEmpty then body else headerText ++ "\n\n" ++ body

private def renderSection (name : String) (body : String) : String :=
  s!"[{name}]\n{body}"

private def renderCounts? (counts : Beam.Broker.SyncDiagnosticCounts) : Option String :=
  let entries : List (Nat × String) := [
    (counts.error, "error"),
    (counts.warning, "warning"),
    (counts.information, "info"),
    (counts.hint, "hint"),
    (counts.unknown, "unknown")
  ]
  let parts := entries.filterMap fun (n, label) => if n > 0 then some s!"{n} {label}" else none
  if parts.isEmpty then none else some (String.intercalate ", " parts)

private def formatBlockingFlags (saveBlocking completionBlocking : Bool) : String :=
  let flags :=
    (if saveBlocking then ["save_blocking"] else []) ++
    (if completionBlocking then ["completion_blocking"] else [])
  if flags.isEmpty then "" else s!" ({String.intercalate ", " flags})"

/-- First line of a multiline diagnostic, plus the number of omitted non-blank lines. -/
def compactDiagnosticMessage (message : String) : String :=
  match message.splitOn "\n" with
  | [] => ""
  | first :: rest =>
      let omitted := (rest.filter (fun line => !line.trimAscii.toString.isEmpty)).length
      if omitted == 0 then first
      else s!"{first} ({omitted} more {if omitted == 1 then "line" else "lines"})"

private def formatDeclSuffix : Option String → String
  | some decl => s!" in `{decl}`"
  | none => ""

private def renderBlockingDiagnostic (diag : Beam.Broker.SyncBlockingDiagnostic) (compact : Bool := false) : String :=
  let range := formatRange diag.range
  let decl := formatDeclSuffix diag.declaration?
  let sev := Beam.Output.diagnosticSeverityName diag.severity?
  let flags := formatBlockingFlags diag.saveBlocking diag.completionBlocking
  let msg := if compact then compactDiagnosticMessage diag.message else diag.message
  s!"{range}{decl}: {sev}{flags}\n{indentBlock 2 msg}"

private def renderStreamDiagnostic (diag : Beam.Broker.StreamDiagnostic) (compact : Bool := false) : String :=
  let range := formatRange diag.range
  let decl := formatDeclSuffix diag.declaration?
  let sev := Beam.Output.diagnosticSeverityName diag.severity?
  let flags := formatBlockingFlags (diag.saveBlocking? == some true) diag.completionBlocking
  let msg := if compact then compactDiagnosticMessage diag.message else diag.message
  s!"{range}{decl}: {sev}{flags}\n{indentBlock 2 msg}"

private def renderBlockingMessage (msg : Beam.Broker.SyncBlockingCommandMessage) : String :=
  let flags := formatBlockingFlags msg.saveBlocking msg.completionBlocking
  s!"message:{flags}\n{indentBlock 2 msg.message}"

private def syncHeaderAndSections
    (result : Beam.Broker.SyncFileResult)
    (includeVersion : Bool := true)
    (progress? : Option Beam.Broker.SyncFileProgress := none)
    (compact : Bool := false) : List String × List String := Id.run do
  let mut header : List String := []
  if includeVersion then
    header := header ++ [s!"v{result.version}"]
  if result.refreshed then
    header := header ++ ["refreshed: true"]
  header := header ++ [s!"save_ready: {result.readiness.saveReady}"]
  if let some reason := Beam.Output.syncShownReason? result then
    header := header ++ [s!"reason: {reason}"]
  if let some summary := renderCounts? result.diagnostics.counts then
    header := header ++ [s!"counts: {summary}"]
  header := header ++ formatOptionalProgress progress?

  let mut sections : List String := []
  let blockingItems :=
    result.readiness.blockingDiagnostics.toList.map (renderBlockingDiagnostic · compact) ++
    result.readiness.blockingMessages.toList.map renderBlockingMessage
  if !blockingItems.isEmpty then
    sections := sections ++ [renderSection "blocking" (String.intercalate "\n\n" blockingItems)]

  let dedupedItems := Beam.Output.syncVisibleItems result
  if !dedupedItems.isEmpty then
    let rendered := dedupedItems.toList.map (renderStreamDiagnostic · compact)
    sections := sections ++ [renderSection "diagnostics" (String.intercalate "\n\n" rendered)]
  return (header, sections)

private def renderSync
    (result : Beam.Broker.SyncFileResult)
    (progress? : Option Beam.Broker.SyncFileProgress := none)
    (compact : Bool := false) : String :=
  let (header, sections) := syncHeaderAndSections result (includeVersion := true) progress? compact
  joinSections header sections

private def renderSave
    (result : Beam.Broker.SaveOleanResult)
    (workspaceRoot? : Option System.FilePath := none)
    (progress? : Option Beam.Broker.SyncFileProgress := none) : String :=
  let (syncHdr, syncSecs) := syncHeaderAndSections result.sync (includeVersion := false) none
  let header :=
    [
      s!"v{result.version}",
      s!"module: {result.module}",
      s!"source_hash: {result.sourceHash}",
      s!"trace: {Beam.Output.displayPath workspaceRoot? result.trace}"
    ] ++ syncHdr ++ formatOptionalProgress progress?
  joinSections header syncSecs

private def renderCloseSave
    (result : Beam.Broker.CloseSaveResult)
    (workspaceRoot? : Option System.FilePath := none)
    (progress? : Option Beam.Broker.SyncFileProgress := none) : String :=
  let header := [s!"closed: {result.closed}"] ++ formatOptionalProgress progress?
  joinSections header [renderSection "saved" (renderSave result.saved workspaceRoot?)]

private def renderGoalsList (goals : Array Beam.LSP.Lib.Goal) : String :=
  let items := goals.toList.zipIdx.map fun (goal, idx) =>
    s!"{idx + 1}:\n{indentBlock 2 (Beam.Output.renderGoal goal)}"
  String.intercalate "\n\n" items

private def renderGoals
    (proofState : Beam.LSP.Lib.ProofState)
    (version? : Option Nat)
    (progress? : Option Beam.Broker.SyncFileProgress) : String :=
  let header :=
    version?.toList.map (s!"v{·}") ++
    [s!"goals: {proofState.goals.size}"] ++
    formatOptionalProgress progress?
  if proofState.goals.isEmpty then
    joinSections header []
  else
    joinSections header [renderSection "goals" (renderGoalsList proofState.goals)]

private def renderProfileSections (profile : Beam.LSP.RunAt.Profile.Result) : List String := Id.run do
  let projected := Beam.Output.projectProfile profile
  let mut summaryLines : List String := [
    s!"elapsed_ms: {Beam.Output.formatTenthsMs projected.elapsedTenthsMs}",
    s!"initial_threshold_ms: {projected.initialThresholdMs}",
    s!"collapsed_spans: {projected.collapsedSpans}",
    s!"omitted_from_top: {projected.omittedFromTop}"
  ]
  if projected.truncated then
    summaryLines := summaryLines ++ ["truncated: true"]
  let mut sections : List String := [renderSection "profile" (String.intercalate "\n" summaryLines)]

  if !projected.topSpans.isEmpty then
    let hasInner := projected.topSpans.any (·.inner?.isSome)
    let cols :=
      if hasInner then
        ["span", "category", "duration_ms", "tag", "label",
         "inner_span", "inner_category", "inner_duration_ms", "inner_tag", "inner_label"]
      else
        ["span", "category", "duration_ms", "tag", "label"]
    let rows := projected.topSpans.toList.map fun chain =>
      let outerCells := [
        toString chain.outer.span,
        chain.outer.category,
        Beam.Output.formatTenthsMs chain.outer.durationTenthsMs,
        chain.outer.tag,
        chain.outer.label?.getD ""
      ]
      if !hasInner then
        tsvRow outerCells
      else
        let innerCells :=
          match chain.inner? with
          | some inner => [
              toString inner.span,
              inner.category,
              Beam.Output.formatTenthsMs inner.durationTenthsMs,
              inner.tag,
              inner.label?.getD ""
            ]
          | none => ["", "", "", "", ""]
        tsvRow (outerCells ++ innerCells)
    sections := sections ++ [renderSection "top_spans" (String.intercalate "\n" (tsvRow cols :: rows))]

  if !projected.phaseSpans.isEmpty then
    let cols := ["span", "category", "duration_ms", "tag", "label"]
    let rows := projected.phaseSpans.toList.map fun entry =>
      tsvRow [
        toString entry.span,
        entry.category,
        Beam.Output.formatTenthsMs entry.durationTenthsMs,
        entry.tag,
        entry.label?.getD ""
      ]
    sections := sections ++ [renderSection "phase_spans" (String.intercalate "\n" (tsvRow cols :: rows))]

  if !projected.spans.isEmpty then
    let cols := ["span", "parent", "thread", "start_ms", "duration_ms", "category", "tag", "range", "label"]
    let rows := projected.spans.toList.map fun span =>
      tsvRow [
        toString span.index,
        span.parent?.map toString |>.getD "",
        toString span.thread,
        Beam.Output.formatTenthsMs span.startTenthsMs,
        Beam.Output.formatTenthsMs span.durationTenthsMs,
        span.category,
        span.tag,
        span.range?.map formatRange |>.getD "",
        span.label?.getD ""
      ]
    sections := sections ++ [renderSection "spans" (String.intercalate "\n" (tsvRow cols :: rows))]
  return sections

private def renderRunAt
    (result : Beam.Output.RunAtBrokerResult)
    (version? : Option Nat)
    (progress? : Option Beam.Broker.SyncFileProgress) : String := Id.run do
  let mut header : List String :=
    version?.toList.map (s!"v{·}") ++
    [s!"success: {result.success}"] ++
    (match result.basis? with
    | some .tactic => ["basis: tactic"]
    | some .command => ["basis: command"]
    | none => [])
  if let some ps := result.proofState? then
    header := header ++ [s!"goals: {ps.goals.size}"]
  header := header ++ formatOptionalProgress progress?

  let mut sections : List String := []
  if !result.messages.isEmpty then
    let rendered := result.messages.toList.map fun msg =>
      s!"{msg.severity}:\n{indentBlock 2 msg.text}"
    sections := sections ++ [renderSection "messages" (String.intercalate "\n\n" rendered)]
  if !result.traces.isEmpty then
    let rendered := result.traces.toList.zipIdx.map fun (t, idx) =>
      s!"{idx + 1}:\n{indentBlock 2 t}"
    sections := sections ++ [renderSection "traces" (String.intercalate "\n\n" rendered)]
  if let some ps := result.proofState? then
    if !ps.goals.isEmpty then
      sections := sections ++ [renderSection "goals" (renderGoalsList ps.goals)]
  if let some profile := result.profile? then
    sections := sections ++ renderProfileSections profile
  return joinSections header sections

private def todoKindSectionName : Beam.LSP.Todo.TodoKind → String
  | .diagnostic => "diagnostics"
  | .hole => "holes"
  | .sorry => "sorries"
  | .incompleteProof => "incomplete_proofs"
  | .codeAction => "code_actions"

private def todoKindOrder : List Beam.LSP.Todo.TodoKind :=
  let preferred : List Beam.LSP.Todo.TodoKind :=
    [.diagnostic, .hole, .sorry, .incompleteProof, .codeAction]
  let extras := Beam.LSP.Todo.TodoKind.all.toList.filter (!preferred.contains ·)
  preferred ++ extras

private def isCannedTodoMessage (kind : Beam.LSP.Todo.TodoKind) (msg : String) : Bool :=
  match kind with
  | .hole => msg == "term hole"
  | .sorry => msg == "syntactic sorry"
  | .incompleteProof => msg == "incomplete proof"
  | .diagnostic | .codeAction => false

private def renderTodoEdit (edit : Beam.Output.TextEditEntry) : String :=
  let pathPrefix :=
    match edit.path? with
    | some p => s!"{p} "
    | none => ""
  let range := formatRange edit.range
  if edit.newText.isEmpty then
    s!"  delete {pathPrefix}{range}"
  else
    -- Always JSON-quote edit replacement text so indentation and trailing newlines stay exact.
    s!"  edit {pathPrefix}{range} -> {(toJson edit.newText).compress}"

/-- Non-default option flags, which change what the operation does to existing files. -/
private def formatOptionFlags (flags : List (Bool × String)) : String :=
  let set := flags.filterMap fun (on, name) => if on then some name else none
  if set.isEmpty then "" else s!" ({String.intercalate ", " set})"

private def createOptionFlags : Option Lean.Lsp.CreateFile.Options → String
  | some options =>
      formatOptionFlags [(options.overwrite, "overwrite"), (options.ignoreIfExists, "ignore_if_exists")]
  | none => ""

private def renderTodoResourceOp : Beam.Output.ResourceOpEntry → String
  | .create path options? => s!"  resource_op: create {path}{createOptionFlags options?}"
  | .rename oldPath newPath options? =>
      s!"  resource_op: rename {oldPath} -> {newPath}{createOptionFlags options?}"
  | .delete path options? =>
      let flags := match options? with
        | some options =>
            formatOptionFlags [(options.recursive, "recursive"),
              (options.ignoreIfNotExists, "ignore_if_not_exists")]
        | none => ""
      s!"  resource_op: delete {path}{flags}"

private def renderTodoItem
    (workspaceRoot? : Option System.FilePath)
    (documentUri : Lean.Lsp.DocumentUri)
    (item : Beam.LSP.Todo.TodoItem) : String := Id.run do
  let rangeStr := formatRange item.range
  let startPosStr := formatPosition item.range.start
  -- A missing position means no source position selects the item's goals, which differs from a
  -- position equal to the range start; only the latter may be left implicit.
  let runAtSuffix :=
    match item.runAtPosition? with
    | some pos =>
        let ra := formatPosition pos
        if ra == startPosStr then "" else s!" (run_at {ra})"
    | none => " (run_at none)"
  let goalParts : List String :=
    match item.proofState? with
    | some ps =>
        let goals := ps.goals.map Beam.Output.renderGoal
        if goals.size == 1 then
          [indentBlock 2 goals[0]!]
        else if goals.size > 1 then
          [String.intercalate "\n\n" <| goals.toList.zipIdx.map fun (g, idx) =>
            s!"  goal {idx + 1}:\n{indentBlock 4 g}"]
        else
          []
    | none => []

  match item.kind with
  | .diagnostic =>
      let sev := Beam.Output.diagnosticSeverityName item.severity?
      let msg := item.message?.getD ""
      -- An error from a failing tactic carries the goals that tactic saw.
      let goalSuffix := if goalParts.isEmpty then "" else "\n" ++ String.intercalate "\n" goalParts
      return s!"{rangeStr}{runAtSuffix}: {sev}\n{indentBlock 2 msg}{goalSuffix}"
  | .codeAction =>
      let mut lines : List String := []
      match item.codeAction? with
      | some action =>
          let compact := Beam.Output.compactCodeAction workspaceRoot? documentUri action
          let unresolved := if compact.unresolved then " (resolved: false)" else ""
          lines := [s!"{rangeStr}{runAtSuffix}: {compact.title}{unresolved}"]
          lines := lines ++ compact.edits.toList.map renderTodoEdit
          lines := lines ++ compact.resourceOps.toList.map renderTodoResourceOp
      | none =>
          lines := [s!"{rangeStr}{runAtSuffix}:"]
      return String.intercalate "\n" lines
  | .hole | .sorry | .incompleteProof =>
      let mut bodyParts : List String := []
      if let some msg := item.message? then
        if !msg.isEmpty && !isCannedTodoMessage item.kind msg then
          bodyParts := bodyParts ++ [indentBlock 2 msg]
      bodyParts := bodyParts ++ goalParts
      let hdr := s!"{rangeStr}{runAtSuffix}:"
      if bodyParts.isEmpty then hdr else hdr ++ "\n" ++ String.intercalate "\n" bodyParts

private def renderTodo
    (result : Beam.LSP.Todo.TodoResult)
    (workspaceRoot? : Option System.FilePath)
    (progress? : Option Beam.Broker.SyncFileProgress) : String := Id.run do
  let header : List String :=
    [s!"v{result.version}", s!"items: {result.items.size}"] ++ formatOptionalProgress progress?

  let mut sections : List String := []
  for kind in todoKindOrder do
    let matching := result.items.filter (·.kind == kind)
    if !matching.isEmpty then
      let rendered := matching.toList.map (renderTodoItem workspaceRoot? result.uri)
      sections := sections ++ [renderSection (todoKindSectionName kind) (String.intercalate "\n\n" rendered)]
  return joinSections header sections

private def renderSearch
    (result : Beam.LSP.Search.Result)
    (version? : Option Nat)
    (progress? : Option Beam.Broker.SyncFileProgress) : String :=
  let header :=
    version?.toList.map (s!"v{·}") ++
    formatCount "matches" result.hits.size result.totalMatches ++
    formatOptionalProgress progress?
  if result.hits.isEmpty then
    joinSections header []
  else
    let rendered := result.hits.toList.map fun hit =>
      let modPart :=
        match hit.module? with
        | some m => s!" ({m})"
        | none => ""
      let docPart :=
        match hit.doc? with
        | some d => s!"\n  doc:\n{indentBlock 4 d}"
        | none => ""
      s!"{hit.kind.key} {hit.name}{modPart}:\n{indentBlock 2 hit.type}{docPart}"
    joinSections header [renderSection "hits" (String.intercalate "\n\n" rendered)]

private def renderLocations
    (locations : Array Beam.Output.LocationEntry)
    (total : Nat)
    (version? : Option Nat)
    (progress? : Option Beam.Broker.SyncFileProgress) : String :=
  let header :=
    version?.toList.map (s!"v{·}") ++
    formatCount "locations" locations.size total ++
    formatOptionalProgress progress?
  if locations.isEmpty then
    joinSections header []
  else
    let rows := locations.toList.map fun loc => tsvRow [loc.path, formatRange loc.range]
    let table := String.intercalate "\n" (tsvRow ["path", "range"] :: rows)
    joinSections header [renderSection "locations" table]

private def renderHover
    (hover? : Option Lean.Lsp.Hover)
    (version? : Option Nat)
    (progress? : Option Beam.Broker.SyncFileProgress) : String :=
  let baseHeader := version?.toList.map (s!"v{·}")
  match hover? with
  | none =>
      let header := baseHeader ++ formatOptionalProgress progress? ++ ["contents: none"]
      joinSections header []
  | some hover =>
      let rangeHdr := hover.range?.toList.map fun r => s!"range: {formatRange r}"
      let header := baseHeader ++ rangeHdr ++ formatOptionalProgress progress?
      joinSections header [hover.contents.value]

private def renderClose
    (closed : Bool)
    (progress? : Option Beam.Broker.SyncFileProgress) : String :=
  String.intercalate "\n" ([s!"closed: {closed}"] ++ formatOptionalProgress progress?)

/-- Render `beam_version` directly from `Beam.Version.Identity` so every field is preserved. -/
def renderBeamVersion (identity : Beam.Version.Identity) : String :=
  let optStr (key : String) (v? : Option String) : List String :=
    v?.toList.map (s!"{key}: {·}")
  let optBool (key : String) (v? : Option Bool) : List String :=
    v?.toList.map (s!"{key}: {·}")
  let lines :=
    [
      s!"name: {identity.name}",
      s!"version: {identity.version}"
    ] ++
    optStr "mcp_protocol" identity.mcpProtocol? ++
    optStr "wrapper" identity.wrapper? ++
    optStr "beam_home" identity.beamHome? ++
    optStr "beam_cli" identity.beamCli? ++
    optStr "server_binary" identity.serverBinary? ++
    optStr "runtime_payload" identity.runtimePayload? ++
    optStr "manifest" identity.manifest? ++
    optStr "source_commit" identity.sourceCommit? ++
    optStr "bundled_lean" identity.bundledLean? ++
    optStr "source_branch" identity.sourceBranch? ++
    optBool "source_dirty" identity.sourceDirty? ++
    optStr "active_root" identity.activeRoot? ++
    optBool "runtime_active" identity.runtimeActive? ++
    optBool "runtime_current" identity.runtimeCurrent? ++
    optStr "runtime_error" identity.runtimeError?
  String.intercalate "\n" lines

/-- Render `lean_drop_workspace` directly from its typed outcome. -/
def renderDropWorkspace (dropped : Bool) (reason? : Option String := none) : String :=
  let lines :=
    [s!"dropped: {dropped}"] ++
    reason?.toList.map (s!"reason: {·}")
  String.intercalate "\n" lines

/-- Render a typed `Beam.Output.ProjectedResponse` into compact LLM-native text. -/
def renderProjectedResponse
    (resp : Beam.Output.ProjectedResponse)
    (presentation : Beam.Lean.Presentation := {}) : String :=
  let version? := resp.version?
  let progress? := resp.documentProgress?
  match resp.payload with
  | .sync result => renderSync result progress? presentation.compactDiagnostics
  | .save result => renderSave result resp.workspaceRoot? progress?
  | .closeSave result => renderCloseSave result resp.workspaceRoot? progress?
  | .runAt result => renderRunAt result version? progress?
  | .goals proofState => renderGoals proofState version? progress?
  | .todo result => renderTodo result resp.workspaceRoot? progress?
  | .search result => renderSearch result version? progress?
  | .hover hover? => renderHover hover? version? progress?
  | .definition locations => renderLocations locations locations.size version? progress?
  | .references locations total _ => renderLocations locations total version? progress?
  | .close closed => renderClose closed progress?
  | .opaque json =>
      let header := version?.toList.map (s!"v{·}") ++ formatOptionalProgress progress?
      joinSections header [Beam.orderedJsonCompact json]

private def workerRecoveryKind : Beam.Broker.WorkerRecovery → String × Option String
  | .newHelper => ("newHelper", none)
  | .newBackend => ("newBackend", none)
  | .restartWorkspace => ("restartWorkspace", none)
  | .sync uri => ("sync", some uri)

private def renderStringListSection (name : String) (items : Array String) : List String :=
  if items.isEmpty then [] else [renderSection name (String.intercalate "\n" items.toList)]

/-- Condense a stale-sync blocking diagnostic that carries a `lake setup-file` log for MCP text:
drop `info:`, `trace:`, and `LEAN_PATH=` log lines, show at most six of the rest, and count every
omitted line so the loss stays visible. CLI JSON keeps the full message. -/
private def condenseSetupFailureMessage (message : String) : String :=
  if !message.contains "LEAN_PATH=" && !message.contains "lake setup-file" then
    message
  else
    let lines := (message.splitOn "\n").filter (!·.trimAscii.toString.isEmpty)
    let isLog := fun (raw : String) =>
      let line := raw.trimAscii.toString
      line.contains "LEAN_PATH=" || line.startsWith "trace:" || line.startsWith "info: "
    let kept := lines.filter (!isLog ·)
    let shown := (if kept.isEmpty then lines else kept).take 6
    let omitted := lines.length - shown.length
    String.intercalate "\n" <|
      shown ++ (if omitted == 0 then [] else [s!"... ({omitted} more lines omitted)"])

private def renderCompactBlockingDiagnostic (diag : Beam.Broker.SyncBlockingDiagnostic) : String :=
  renderBlockingDiagnostic { diag with message := condenseSetupFailureMessage diag.message }

/-- Render a structured Beam `OutputError` into compact LLM-native text. -/
def renderToolError
    (err : Beam.Output.OutputError)
    (workspaceRoot? : Option System.FilePath := none) : String := Id.run do
  let mut header : List String := [s!"error: {err.code}"]
  if err.message.contains '\n' then
    header := header ++ [s!"message:\n{indentBlock 2 err.message}"]
  else
    header := header ++ [s!"message: {err.message}"]
  header := header ++ formatOptionalProgress err.documentProgress?

  let mut sections : List String := []
  if let some typed := err.typedData? then
      match typed with
      | .versionMismatch expectedVersion acceptedVersion currentVersion? uri? =>
          header := header ++ [
            "reason: documentVersionMismatch",
            s!"expected_version: {expectedVersion}",
            s!"accepted_version: {acceptedVersion}"
          ]
          if let some cv := currentVersion? then
            header := header ++ [s!"current_version: {cv}"]
          if let some uri := uri? then
            header := header ++ [s!"path: {Beam.Output.normalizeLspUri workspaceRoot? uri}"]
      | .documentState reason uri currentVersion? =>
          header := header ++ [
            s!"reason: {reason}",
            s!"path: {Beam.Output.normalizeLspUri workspaceRoot? uri}"
          ]
          if let some cv := currentVersion? then
            header := header ++ [s!"current_version: {cv}"]
      | .textHashMismatch expectedHash actualHash uri =>
          header := header ++ [
            s!"expected_hash: {expectedHash}",
            s!"actual_hash: {actualHash}",
            s!"path: {Beam.Output.normalizeLspUri workspaceRoot? uri}"
          ]
      | .workerRecovery recovery originalData? =>
          let (kind, uri?) := workerRecoveryKind recovery
          header := header ++ [s!"recovery: {kind}"]
          if let some uri := uri? then
            header := header ++ [s!"path: {Beam.Output.normalizeLspUri workspaceRoot? uri}"]
          if let some orig := originalData? then
            sections := sections ++ [renderSection "original_data" (Beam.orderedJsonCompact orig)]
      | .syncError sync reason? =>
          if let some reason := reason? then
            header := header ++ [s!"reason: {reason}", s!"path: {sync.path}"]
          sections := sections ++ [renderSection "sync" (renderSync sync)]
      | .saveSetup reason path =>
          header := header ++ [s!"reason: {reason}", s!"path: {path}"]
      | .saveImportsChanged sync path changed unresolved recovery =>
          header := header ++ [s!"path: {path}"]
          sections := sections ++
            renderStringListSection "changed_imports" changed ++
            renderStringListSection "unresolved_imports" unresolved ++
            renderStringListSection "recovery_plan" (recovery.map (·.toMcpString)) ++
            [renderSection "sync" (renderSync sync)]
      | .savedDocumentChanged saved currentVersion? =>
          header := header ++ ["reason: savedDocumentChanged", "closed: false"]
          if let some cv := currentVersion? then
            header := header ++ [s!"current_version: {cv}"]
          sections := sections ++ [renderSection "saved" (renderSave saved workspaceRoot?)]
      | .savedFailure saved originalData? =>
          sections := sections ++ [renderSection "saved" (renderSave saved workspaceRoot?)]
          if let some orig := originalData? then
            sections := sections ++ [renderSection "original_data" (Beam.orderedJsonCompact orig)]
      | .staleSync targetPath staleDirectDeps saveDeps completionBlockingDiagnostics recoveryPlan =>
          header := header ++ [s!"target_path: {targetPath}"]
          if !staleDirectDeps.isEmpty then
            let cols := ["module", "path", "needs_save"]
            let rows := staleDirectDeps.toList.map fun dep =>
              tsvRow [dep.module, dep.path, toString dep.needsSave]
            sections := sections ++ [
              renderSection "stale_direct_deps" (String.intercalate "\n" (tsvRow cols :: rows))
            ]
          sections := sections ++ renderStringListSection "save_deps" saveDeps
          if !completionBlockingDiagnostics.isEmpty then
            let rendered := completionBlockingDiagnostics.toList.map renderCompactBlockingDiagnostic
            sections := sections ++ [
              renderSection "completion_blocking_diagnostics" (String.intercalate "\n\n" rendered)
            ]
          sections := sections ++ renderStringListSection "recovery_plan" (recoveryPlan.map (·.toMcpString))
      | .cleanupFailure operation status error? processJob? temporaryDirectory? outputCapture? operationResponse? =>
          header := header ++ [
            "reason: helperCleanupFailed",
            s!"operation: {operation}",
            s!"operation_status: {status}"
          ]
          if let some v := processJob? then
            header := header ++ [s!"process_job: {v}"]
          if let some v := temporaryDirectory? then
            header := header ++ [s!"temporary_directory: {v}"]
          if let some v := outputCapture? then
            header := header ++ [s!"output_capture: {v}"]
          if let some e := error? then
            sections := sections ++ [renderSection "operation_error" (Beam.orderedJsonCompact e)]
          if let some resp := operationResponse? then
            sections := sections ++ [renderSection "operation_response" (Beam.orderedJsonCompact resp)]
      | .unconfirmedOperation operationMayHaveCompleted =>
          header := header ++ [s!"operation_may_have_completed: {operationMayHaveCompleted}"]
      | .helperError helperError =>
          sections := sections ++ [renderSection "helper_error" (Beam.orderedJsonCompact helperError)]
      | .observedResponse response =>
          sections := sections ++ [renderSection "observed_response" (Beam.orderedJsonCompact (toJson response))]
      | .projectionFailure detail originalData =>
          header := header ++ [s!"projection_error: {detail}"]
          sections := sections ++ [renderSection "original_data" (Beam.orderedJsonCompact originalData)]
      | .control json =>
          sections := sections ++ [renderSection "data" (Beam.orderedJsonCompact json)]
      | .opaque originalData =>
          if originalData == Json.null then
            header := header ++ ["original_data: null"]
          else
            sections := sections ++ [renderSection "original_data" (Beam.orderedJsonCompact originalData)]
  return joinSections header sections

end Beam.Mcp
