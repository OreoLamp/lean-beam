/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.Config
import Beam.Broker.Protocol
import BeamTest.Assert

open Lean
open Lean.Lsp
open Beam.Broker
open BeamTest.Assert.Pure

/-! Broker request wire codecs, routing policies, and backend configuration binding. -/

namespace BeamTest.Broker.RequestProtocolTest

/-- Each authored literal decodes to the fields it names and re-encodes to itself, so neither a paired
encoder/decoder rename nor a compensating codec bug passes. -/
@[beam_case pure "broker.request-decoding"]
def flatRequestDecoding : Except String Unit := do
  let uriRange : Lsp.Range := ⟨⟨0, 2⟩, ⟨1, 4⟩⟩
  let atPosition := fun (args : RequestPosition) =>
    args.path == "Demo.lean" && args.version? == some 7 && args.line == 0 && args.character == 2
  let isHandle := fun (actual : Handle) =>
    actual.workspaceId == "handle-workspace" && actual.epoch == 1 && actual.session == "session" &&
      actual.raw == json% {value: "raw"}
  let rows : Array (Json × (RequestPayload → Bool)) := #[
    (json% {op: "ensure"}, (·.op == .ensure)),
    (json% {op: "open_docs"}, (·.op == .openDocs)),
    (json% {op: "cancel", cancelRequestId: "req-1"}, fun
      | .cancel id => id == "req-1"
      | _ => false),
    (json% {op: "update_file", path: "Demo.lean"}, fun
      | .updateFile args => args.path == "Demo.lean"
      | _ => false),
    (json% {op: "sync_file", path: "Demo.lean", diagnosticScope: "errors", diagnosticsInResult: true},
      fun
      | .syncFile args =>
          args.path == "Demo.lean" && args.diagnosticScope? == some .errors &&
            args.diagnosticsInResult? == some true
      | _ => false),
    (json% {op: "refresh_file", path: "Refresh.lean"}, fun
      | .refreshFile args => args.path == "Refresh.lean"
      | _ => false),
    (json% {op: "close", path: "Demo.lean", diagnosticScope: "all", saveArtifacts: true}, fun
      | .close args => args.path == "Demo.lean" && args.diagnosticScope? == some .all &&
          args.saveArtifacts? == some true
      | _ => false),
    (json% {op: "run_at", path: "Demo.lean", version: 7, line: 0, character: 2, text: "exact h"}, fun
      | .runAt args => atPosition args.toRequestPosition && args.text == "exact h" &&
          args.storeHandle?.isNone && args.profile?.isNone
      | _ => false),
    (json% {op: "run_at", path: "Demo.lean", line: 0, character: 2, text: "exact h",
      storeHandle: true, profile: true}, fun
      | .runAt args => args.version?.isNone && args.storeHandle? == some true && args.profile? == some true
      | _ => false),
    (json% {op: "hover", path: "Demo.lean", version: 7, line: 0, character: 2}, fun
      | .hover args => atPosition args
      | _ => false),
    (json% {op: "signature_help", path: "Demo.lean", version: 7, line: 0, character: 2}, fun
      | .signatureHelp args => atPosition args
      | _ => false),
    (json% {op: "definition", path: "Demo.lean", version: 7, line: 0, character: 2}, fun
      | .definition args => atPosition args
      | _ => false),
    (json% {op: "references", path: "Demo.lean", version: 7, line: 0, character: 2,
      includeDeclaration: false, limit: 5}, fun
      | .references args => atPosition args.toRequestPosition &&
          args.includeDeclaration? == some false && args.limit? == some 5
      | _ => false),
    (json% {op: "document_symbols", path: "Demo.lean", version: 7}, fun
      | .documentSymbols args => args.path == "Demo.lean" && args.version? == some 7
      | _ => false),
    (json% {op: "workspace_symbols", query: "Demo"}, fun
      | .workspaceSymbols args => args.query == "Demo"
      | _ => false),
    (json% {op: "code_action_resolve", path: "Demo.lean", version: 7, codeAction: {title: "Resolve"}}, fun
      | .codeActionResolve args => args.path == "Demo.lean" && args.version? == some 7 &&
          args.codeAction.title == "Resolve"
      | _ => false),
    (json% {op: "save_olean", path: "Demo.lean", diagnosticScope: "all"}, fun
      | .saveOlean args => args.path == "Demo.lean" && args.diagnosticScope? == some .all
      | _ => false),
    (json% {op: "goals", path: "Demo.lean", version: 7, line: 0, character: 2, mode: "before"}, fun
      | .goals args => atPosition args.toRequestPosition && args.mode? == some .before
      | _ => false),
    (json% {op: "goals", path: "Demo.lean", version: 7, line: 0, character: 2, mode: "after"}, fun
      | .goals args => args.mode? == some .after
      | _ => false),
    (json% {op: "todo", path: "Demo.lean", version: 7, range: {startLine: 0, endLine: 2}, kinds: ["sorry"]},
      fun
      | .todo args => args.path == "Demo.lean" && args.version? == some 7 &&
          args.range? == some (.lines 0 2) && args.kinds? == some #[.sorry]
      | _ => false),
    (json% {op: "todo", path: "Demo.lean", range: {
      start: {line: 0, character: 2}, "end": {line: 1, character: 4}}}, fun
      | .todo args => args.path == "Demo.lean" && args.range? == some (.chars uriRange)
      | _ => false),
    (json% {op: "search", path: "Demo.lean", version: 7, query: "Nat.add",
      modulePrefix: "Nat", kind: "theorem", limit: 5}, fun
      | .search args => args.path == "Demo.lean" && args.version? == some 7 &&
          args.query == "Nat.add" && args.modulePrefix? == some "Nat" &&
          args.kind? == some .theorem && args.limit? == some 5
      | _ => false),
    (json% {op: "run_with", path: "Demo.lean", text: "simp", handle: {
      workspaceId: "handle-workspace", epoch: 1, session: "session", raw: {value: "raw"}}}, fun
      | .runWith args => args.path == "Demo.lean" && args.text == "simp" && isHandle args.handle &&
          args.profile?.isNone
      | _ => false),
    (json% {op: "run_with", path: "Demo.lean", text: "simp", storeHandle: false, linear: true, profile: false,
      handle: {workspaceId: "handle-workspace", epoch: 1, session: "session", raw: {value: "raw"}}}, fun
      | .runWith args => args.storeHandle? == some false && args.linear? == some true &&
          args.profile? == some false
      | _ => false),
    (json% {op: "release", path: "Demo.lean", handle: {
      workspaceId: "handle-workspace", epoch: 1, session: "session", raw: {value: "raw"}}}, fun
      | .release args => args.path == "Demo.lean" && isHandle args.handle
      | _ => false),
    (json% {op: "init_workspace", root: "/workspace", workspaceMode: "set"}, fun
      | .initWorkspace args => args.root == "/workspace" && args.workspaceMode? == some .set
      | _ => false),
    (json% {op: "list_workspaces"}, (·.op == .listWorkspaces)),
    (json% {op: "drop_workspace"}, (·.op == .dropWorkspace)),
    (json% {op: "stats"}, (·.op == .stats)),
    (json% {op: "shutdown"}, (·.op == .shutdown))
  ]
  let mut covered := #[]
  for (raw, accepts) in rows do
    let label := s!"flat request {raw.compress}"
    let decoded : Request ← expectOk label (fromJson? raw)
    require s!"{label} preserves the authored payload" (accepts decoded.payload)
    -- The authored literal, not the decoder, is the oracle: a renamed or dropped encoder key fails
    -- here even when the decoder still accepts the literal.
    requireJsonEq s!"{label} re-encodes to its authored wire form" (toJson decoded) raw
    covered := covered.push decoded.op
    match fromJson? (α := Request) (raw.setObjVal! "mystery" (toJson true)) with
    | .error err =>
        require s!"{label} rejects an undeclared field: {err}"
          (err == s!"broker op '{decoded.op.key}' accepts no undeclared or unrelated fields: mystery")
    | .ok _ => throw s!"{label} accepts an undeclared field"
  require "decoder table covers every broker operation" (Op.all.all covered.contains)

/-- These expected policies are authored here rather than computed from the policy under test. -/
@[beam_case pure "broker.operation-routing"]
def workspaceRouting : Except String Unit := do
  let rows : Array (Op × WorkspaceScope × Bool × Bool × Bool) := #[
    (.ensure, .required, true, true, false), (.openDocs, .optional, true, false, false),
    (.cancel, .required, false, false, false), (.updateFile, .required, true, true, false),
    (.syncFile, .required, true, true, false), (.refreshFile, .required, true, true, false),
    (.close, .required, true, true, true), (.runAt, .required, true, true, false),
    (.hover, .required, true, true, false), (.signatureHelp, .required, true, true, false),
    (.definition, .required, true, true, false), (.references, .required, true, true, false),
    (.documentSymbols, .required, true, true, false), (.workspaceSymbols, .required, true, true, false),
    (.codeActionResolve, .required, true, true, false), (.saveOlean, .required, true, true, true),
    (.goals, .required, true, true, false), (.todo, .required, true, true, false),
    (.search, .required, true, true, false), (.runWith, .required, true, true, false),
    (.release, .required, true, true, false), (.initWorkspace, .required, true, false, true),
    (.listWorkspaces, .none, true, false, false), (.dropWorkspace, .required, true, false, true),
    (.stats, .optional, true, false, false), (.shutdown, .none, false, false, false)
  ]
  require "routing table covers every broker operation" (rows.size == Op.all.size && Op.all.all (fun op => rows.any (fun row => row.1 == op)))
  for (op, scope, tracks, session, commits) in rows do
    require s!"{op.key} workspace scope" (op.workspaceScope == scope)
    require s!"{op.key} active-request tracking" (op.tracksActiveRequest == tracks)
    require s!"{op.key} session policy" (op.usesSession == session)
    require s!"{op.key} outcome after a cancel" (op.commitsChange == commits)

@[beam_case pure "broker.runtime-config-binding"]
def brokerConfigBoundary : Except String Unit := do
  let root := System.FilePath.mk "/workspace"
  let plugin := System.FilePath.mk "/beam/libbeam.so"
  let helper := System.FilePath.mk "/beam/bin/daemon"
  let config := BrokerConfig.ofRuntime root {
    command := "lean", plugin, daemonBin := helper
    toolchain := "fixture", identity := ⟨"/beam", "fixture"⟩
  }
  match config.lean? with
  | some leanConfig =>
      require "broker config preserves the Lean command" (leanConfig.command == "lean")
      require "broker config preserves the Lean plugin" (leanConfig.plugin == plugin)
      require "broker config requires the recorded helper" (leanConfig.lakeHelper == helper)
  | none => throw "complete broker config lost the Lean backend"

end BeamTest.Broker.RequestProtocolTest
