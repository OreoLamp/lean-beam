/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.Broker.Readiness
import Beam.Mcp.Render
import BeamTest.Broker.JsonAssert

open Lean
open BeamTest.Broker.JsonAssert

private def requireEq (label actual expected : String) : IO Unit :=
  require s!"{label}:\n--- actual ---\n{actual}\n--- expected ---\n{expected}\n---" (actual == expected)

private def mkPos (line character : Nat) : Lean.Lsp.Position :=
  { line, character }

private def mkRange (sl sc el ec : Nat) : Lean.Lsp.Range :=
  { start := mkPos sl sc, «end» := mkPos el ec }

private def expectProjected
    (label : String)
    (op : Beam.Output.Operation)
    (resp : Beam.Broker.Response)
    (workspaceRoot? : Option System.FilePath := none) : IO Beam.Output.ProjectedResponse :=
  match Beam.Output.projectResponseTyped op resp workspaceRoot? with
  | .ok projected => pure projected
  | .error err => throw <| IO.userError s!"{label}: unexpected projection error {err.code}: {err.message}"

private def checkTsvCell : IO Unit := do
  requireEq "plain cell" (Beam.Mcp.tsvCell "Foo/Bar.lean") "Foo/Bar.lean"
  requireEq "windows path unchanged" (Beam.Mcp.tsvCell "C:\\work\\new\\test.lean") "C:\\work\\new\\test.lean"
  requireEq "internal quote unchanged" (Beam.Mcp.tsvCell "foo\"bar") "foo\"bar"
  requireEq "leading quote escaped" (Beam.Mcp.tsvCell "\"quoted\"") "\"\\\"quoted\\\"\""
  requireEq "tab escaped" (Beam.Mcp.tsvCell "a\tb.lean") "\"a\\u0009b.lean\""
  requireEq "newline escaped" (Beam.Mcp.tsvCell "a\nb") "\"a\\nb\""

private def checkBeamVersion : IO Unit := do
  let fullIdentity : Beam.Version.Identity := {
    name := "lean-beam-mcp"
    version := "0.2.0"
    mcpProtocol? := some "2026-07-28"
    wrapper? := some "/opt/beam/bin/lean-beam-mcp"
    beamHome? := some "/opt/beam"
    beamCli? := some "/opt/beam/bin/lean-beam"
    serverBinary? := some "/opt/beam/libexec/lean-beam-mcp"
    runtimePayload? := some "/opt/beam/lib"
    manifest? := some "/opt/beam/manifest.json"
    sourceCommit? := some "abc1234"
    bundledLean? := some "v4.36.0"
    sourceBranch? := some "main"
    sourceDirty? := some true
    activeRoot? := some "/repo"
    runtimeActive? := some false
    runtimeCurrent? := some false
    runtimeError? := some "manifest stale"
  }
  requireEq "beam_version preserves every Identity field"
    (Beam.Mcp.renderBeamVersion fullIdentity)
    "name: lean-beam-mcp\nversion: 0.2.0\nmcp_protocol: 2026-07-28\nwrapper: /opt/beam/bin/lean-beam-mcp\nbeam_home: /opt/beam\nbeam_cli: /opt/beam/bin/lean-beam\nserver_binary: /opt/beam/libexec/lean-beam-mcp\nruntime_payload: /opt/beam/lib\nmanifest: /opt/beam/manifest.json\nsource_commit: abc1234\nbundled_lean: v4.36.0\nsource_branch: main\nsource_dirty: true\nactive_root: /repo\nruntime_active: false\nruntime_current: false\nruntime_error: manifest stale"

private def checkSyncAndProgress : IO Unit := do
  let cleanSync : Beam.Broker.SyncFileResult := {
    path := "Main.lean"
    version := 3
    diagnostics := { counts := {} }
    readiness := { saveReady := true, reason := "ok" }
  }
  let cleanProj ← expectProjected "clean sync" (.broker .syncFile)
    (Beam.Broker.Response.success (toJson cleanSync))
  requireEq "clean sync omits echoed path"
    (Beam.Mcp.renderProjectedResponse cleanProj)
    "v3\nsave_ready: true"

  let blockingDiag : Beam.Broker.SyncBlockingDiagnostic := {
    range := mkRange 12 4 12 18
    severity? := some .error
    message := "unknown identifier 'foo'\n\nexpected Nat"
    saveBlocking := true
  }
  let warningDiag : Beam.Broker.StreamDiagnostic := {
    uri := "file:///repo/Main.lean"
    path := "Main.lean"
    range := mkRange 4 0 4 5
    severity? := some .warning
    message := "unused variable `x`"
  }
  let dupBlocking : Beam.Broker.StreamDiagnostic := {
    uri := "file:///repo/Main.lean"
    path := "Main.lean"
    range := mkRange 12 4 12 18
    severity? := some .error
    message := "unknown identifier 'foo'\n\nexpected Nat"
    saveBlocking? := some true
  }
  let dirtySync : Beam.Broker.SyncFileResult := {
    path := "Main.lean"
    version := 4
    diagnostics := {
      counts := { error := 1, warning := 1 }
      items? := some #[dupBlocking, warningDiag]
    }
    readiness := {
      saveReady := false
      reason := "documentErrors"
      blockingErrorCount := 1
      blockingDiagnostics := #[blockingDiag]
    }
  }
  let endOnlyProgress : Beam.Broker.SyncFileProgress := {
    updates := 2, done := false, rangeStartLine? := none, rangeEndLine? := some 25
  }
  let dirtyProj ← expectProjected "dirty sync end-only progress" (.broker .syncFile)
    ((Beam.Broker.Response.success (toJson dirtySync)).withFileProgress endOnlyProgress)
  requireEq "dirty sync with end-only progress does not fabricate start=0"
    (Beam.Mcp.renderProjectedResponse dirtyProj)
    "v4\nsave_ready: false\nreason: documentErrors\ncounts: 1 error, 1 warning\nprogress: incomplete (updates=2, range=..25)\n\n[blocking]\n13:4-13:18: error (save_blocking)\n  unknown identifier 'foo'\n\n  expected Nat\n\n[diagnostics]\n5:0-5:5: warning\n  unused variable `x`"

  let bothLinesProgress : Beam.Broker.SyncFileProgress := {
    updates := 5, done := false, rangeStartLine? := some 10, rangeEndLine? := some 42
  }
  let bothProj ← expectProjected "sync both progress lines" (.broker .syncFile)
    ((Beam.Broker.Response.success (toJson cleanSync)).withFileProgress bothLinesProgress)
  requireEq "sync progress with both lines"
    (Beam.Mcp.renderProjectedResponse bothProj)
    "v3\nsave_ready: true\nprogress: incomplete (updates=5, range=10..42)"

  let declCompactSync : Beam.Broker.SyncFileResult := {
    path := "Main.lean"
    version := 5
    refreshed := true
    diagnostics := {
      counts := { error := 1, warning := 1 }
      items? := some #[{ warningDiag with declaration? := some "myHelper" }]
    }
    readiness := {
      saveReady := false
      reason := "documentErrors"
      blockingErrorCount := 1
      blockingDiagnostics := #[{ blockingDiag with declaration? := some "myTheorem" }]
    }
  }
  let declCompactProj ← expectProjected "compact sync with declarations" (.broker .syncFile)
    (Beam.Broker.Response.success (toJson declCompactSync))
  requireEq "compact refreshed sync renders declaration names and headline-only messages"
    (Beam.Mcp.renderProjectedResponse declCompactProj { compactDiagnostics := true })
    "v5\nrefreshed: true\nsave_ready: false\nreason: documentErrors\ncounts: 1 error, 1 warning\n\n[blocking]\n13:4-13:18 in `myTheorem`: error (save_blocking)\n  unknown identifier 'foo' (1 more line)\n\n[diagnostics]\n5:0-5:5 in `myHelper`: warning\n  unused variable `x`"
  -- Compaction is a presentation choice of the caller, not part of the broker result.
  require "the same result renders full messages without the compact presentation"
    ((Beam.Mcp.renderProjectedResponse declCompactProj).contains "  expected Nat")

private def checkSaveReceipt : IO Unit := do
  let sync : Beam.Broker.SyncFileResult := {
    path := "SaveSmoke/B.lean"
    version := 2
    diagnostics := { counts := {} }
    readiness := { saveReady := true, reason := "ok" }
  }
  let saved : Beam.Broker.SaveOleanResult := {
    module := "SaveSmoke.B"
    sourceHash := "deadbeef"
    olean := "/repo/.lake/build/lib/lean/SaveSmoke/B.olean"
    ilean := "/repo/.lake/build/lib/lean/SaveSmoke/B.ilean"
    c := "/repo/.lake/build/ir/SaveSmoke/B.c"
    trace := "/repo/.lake/build/lib/lean/SaveSmoke/B.trace"
    oleanServer? := some "/repo/.lake/build/lib/lean/SaveSmoke/B.olean.server"
    ir? := some "/repo/.lake/build/ir/SaveSmoke/B.ir"
    sync
  }
  let proj ← expectProjected "save receipt" (.broker .saveOlean)
    (Beam.Broker.Response.success (toJson saved)) (some (System.FilePath.mk "/repo"))
  requireEq "save receipt is compact with workspace-relative trace"
    (Beam.Mcp.renderProjectedResponse proj)
    "v2\nmodule: SaveSmoke.B\nsource_hash: deadbeef\ntrace: .lake/build/lib/lean/SaveSmoke/B.trace\nsave_ready: true"

private def checkRunAtAndProfile : IO Unit := do
  let goal : Beam.LSP.Lib.Goal := {
    userName? := some "case1"
    hyps := #[{ names := #["n"], type := "Nat" }]
    goalPrefix := "⊢ "
    target := "n = n"
  }
  let parentSpan : Beam.LSP.RunAt.Profile.Span := {
    parent? := none
    thread := 100
    category := "Elab.definition.value"
    tag := "elab"
    startNs := 0
    stopNs := 12_000_000
    range? := some (mkRange 0 0 2 5)
    label? := some "def foo"
  }
  let childSpan : Beam.LSP.RunAt.Profile.Span := {
    parent? := some 0
    thread := 100
    category := "Kernel"
    tag := "typecheck"
    startNs := 2_000_000
    stopNs := 10_000_000
    range? := some (mkRange 1 2 1 8)
    label? := some "simp"
  }
  let profile : Beam.LSP.RunAt.Profile.Result := {
    elapsedNs := 12_500_000
    initialThresholdMs := 1
    spans := #[parentSpan, childSpan]
    truncated := false
  }
  let rawRunAt := Json.mkObj [
    ("success", toJson true),
    ("basis", toJson Beam.LSP.RunAt.ExecutionBasis.tactic),
    ("messages", toJson (#[{ severity := .information, text := "Nat.add : Nat → Nat → Nat" }] : Array Beam.LSP.RunAt.Message)),
    ("traces", toJson (#[] : Array String)),
    ("proofState", toJson ({ goals := #[goal] } : Beam.LSP.Lib.ProofState)),
    ("profile", toJson profile)
  ]
  let proj ← expectProjected "runAt with profile" (.broker .runAt)
    ((Beam.Broker.Response.success rawRunAt).withDocumentVersion 6)
  requireEq "runAt renders profile top_spans with inner_span, phase_spans, and full raw spans"
    (Beam.Mcp.renderProjectedResponse proj)
    "v6\nsuccess: true\nbasis: tactic\ngoals: 1\n\n[messages]\ninformation:\n  Nat.add : Nat → Nat → Nat\n\n[goals]\n1:\n  case case1\n  n : Nat\n  ⊢ n = n\n\n[profile]\nelapsed_ms: 12.5\ninitial_threshold_ms: 1\ncollapsed_spans: 1\nomitted_from_top: 0\n\n[top_spans]\nspan\tcategory\tduration_ms\ttag\tlabel\tinner_span\tinner_category\tinner_duration_ms\tinner_tag\tinner_label\n0\tElab.definition.value\t12\telab\tdef foo\t1\tKernel\t8\ttypecheck\tsimp\n\n[phase_spans]\nspan\tcategory\tduration_ms\ttag\tlabel\n1\tKernel\t8\ttypecheck\tsimp\n0\tElab.definition.value\t12\telab\tdef foo\n\n[spans]\nspan\tparent\tthread\tstart_ms\tduration_ms\tcategory\ttag\trange\tlabel\n0\t\t0\t0\t12\tElab.definition.value\telab\t1:0-3:5\tdef foo\n1\t0\t0\t2\t8\tKernel\ttypecheck\t2:2-2:8\tsimp"

private def checkTodo : IO Unit := do
  let docUri := "file:///repo/Demo.lean"
  let otherUri := "file:///repo/Other.lean"
  let g1 : Beam.LSP.Lib.Goal := { hyps := #[], goalPrefix := "⊢ ", target := "P" }
  let g2 : Beam.LSP.Lib.Goal := { hyps := #[], goalPrefix := "⊢ ", target := "Q" }
  let tacticGoal : Beam.LSP.Lib.Goal := { hyps := #[{ names := #["h"], type := "P" }], goalPrefix := "⊢ ", target := "Q" }
  let multiEditAction : Lean.Lsp.CodeAction := {
    title := "Try this: refine"
    edit? := some {
      documentChanges? := some #[
        .edit {
          textDocument := { uri := docUri, version? := none }
          edits := #[
            { range := mkRange 2 2 2 7, newText := "exact h" },
            { range := mkRange 3 0 3 4, newText := "" },
            { range := mkRange 4 2 4 7, newText := "  intro x\n  exact x\n" }
          ]
        },
        .edit {
          textDocument := { uri := otherUri, version? := none }
          edits := #[{ range := mkRange 0 0 0 0, newText := "import Foo\n" }]
        },
        .create { uri := "file:///repo/New.lean" }
      ]
    }
  }
  let unresolvedAction : Lean.Lsp.CodeAction := {
    title := "Lazy refactor"
    data? := some (Json.mkObj [("id", toJson 1)])
  }
  let todoResult : Beam.LSP.Todo.TodoResult := {
    uri := docUri
    version := 2
    range := mkRange 0 0 20 0
    items := #[
      {
        kind := .diagnostic
        range := mkRange 1 0 1 5
        runAtPosition? := some (mkPos 1 0)
        severity? := some .error
        message? := some "type mismatch"
      },
      -- A failing tactic's error carries the goals that tactic saw. Its position was dropped because
      -- no source position selects those goals; that must stay distinguishable from a position equal
      -- to the range start.
      {
        kind := .diagnostic
        range := mkRange 3 2 3 9
        runAtPosition? := none
        severity? := some .error
        message? := some "simp made no progress"
        proofState? := some { goals := #[tacticGoal] }
      },
      {
        kind := .hole
        range := mkRange 5 4 5 5
        runAtPosition? := some (mkPos 5 4)
        message? := some "term hole"
        proofState? := some { goals := #[g1] }
      },
      {
        kind := .sorry
        range := mkRange 8 2 8 7
        runAtPosition? := some (mkPos 8 2)
        message? := some "syntactic sorry"
        proofState? := some { goals := #[g1, g2] }
      },
      {
        kind := .incompleteProof
        range := mkRange 12 0 12 10
        runAtPosition? := none
        message? := some "incomplete proof"
        proofState? := some { goals := #[g1] }
      },
      {
        kind := .codeAction
        range := mkRange 2 2 2 7
        runAtPosition? := some (mkPos 2 7)
        codeAction? := some multiEditAction
      },
      {
        kind := .codeAction
        range := mkRange 6 0 6 4
        runAtPosition? := some (mkPos 6 0)
        codeAction? := some unresolvedAction
      }
    ]
  }
  let wholeProj ← expectProjected "whole-file todo" (.broker .todo)
    (Beam.Broker.Response.success (toJson todoResult)) (some (System.FilePath.mk "/repo"))
  let wholeText := Beam.Mcp.renderProjectedResponse wholeProj
  requireEq "todo shows failed-tactic goals, marks a missing run_at, and JSON-quotes multiline edits"
    wholeText
    "v2\nitems: 7\n\n[diagnostics]\n2:0-2:5: error\n  type mismatch\n\n4:2-4:9 (run_at none): error\n  simp made no progress\n  h : P\n  ⊢ Q\n\n[holes]\n6:4-6:5:\n  ⊢ P\n\n[sorries]\n9:2-9:7:\n  goal 1:\n    ⊢ P\n\n  goal 2:\n    ⊢ Q\n\n[incomplete_proofs]\n13:0-13:10 (run_at none):\n  ⊢ P\n\n[code_actions]\n3:2-3:7 (run_at 3:7): Try this: refine\n  edit 3:2-3:7 -> \"exact h\"\n  delete 4:0-4:4\n  edit 5:2-5:7 -> \"  intro x\\n  exact x\\n\"\n  edit Other.lean 1:0-1:0 -> \"import Foo\\n\"\n  resource_op: create New.lean\n\n7:0-7:4: Lazy refactor (resolved: false)"

  let emptyTodo : Beam.LSP.Todo.TodoResult := { uri := docUri, version := 2, range := mkRange 0 0 20 0 }
  let emptyTodoProj ← expectProjected "empty todo" (.broker .todo)
    (Beam.Broker.Response.success (toJson emptyTodo)) (some (System.FilePath.mk "/repo"))
  requireEq "empty todo states its count without echoing the request range"
    (Beam.Mcp.renderProjectedResponse emptyTodoProj)
    "v2\nitems: 0"

private def checkHoverSearchLocationsGoalsCloseDrop : IO Unit := do
  let hover : Lean.Lsp.Hover := {
    contents := { kind := .markdown, value := "```lean\nNat.add : Nat → Nat → Nat\n```" }
    range? := some (mkRange 2 0 2 7)
  }
  let hoverProj ← expectProjected "hover" (.broker .hover)
    ((Beam.Broker.Response.success (toJson (some hover))).withDocumentVersion 2)
  requireEq "hover with markdown"
    (Beam.Mcp.renderProjectedResponse hoverProj)
    "v2\nrange: 3:0-3:7\n\n```lean\nNat.add : Nat → Nat → Nat\n```"

  let emptyHoverProj ← expectProjected "empty hover" (.broker .hover)
    ((Beam.Broker.Response.success Json.null).withDocumentVersion 2)
  requireEq "empty hover"
    (Beam.Mcp.renderProjectedResponse emptyHoverProj)
    "v2\ncontents: none"

  let searchRes : Beam.LSP.Search.Result := {
    hits := #[{
      name := "Nat.add_comm"
      kind := .theorem
      type := "∀ (n m : Nat), n + m = m + n"
      module? := some "Init.Data.Nat.Basic"
      doc? := some "Addition is commutative."
    }]
    totalMatches := 4
    truncated := true
  }
  let searchProj ← expectProjected "search" (.broker .search)
    ((Beam.Broker.Response.success (toJson searchRes)).withDocumentVersion 3)
  requireEq "search"
    (Beam.Mcp.renderProjectedResponse searchProj)
    "v3\nmatches: 4\ntruncated: true\n\n[hits]\ntheorem Nat.add_comm (Init.Data.Nat.Basic):\n  ∀ (n m : Nat), n + m = m + n\n  doc:\n    Addition is commutative."

  let refsRes : Beam.Broker.ReferencesResult := {
    locations := #[
      { uri := "file:///repo/Foo.lean", range := mkRange 1 2 1 6 },
      { uri := "file:///repo/Bar.lean", range := mkRange 9 0 9 4 }
    ]
    total := 10
    truncated := true
  }
  let refsProj ← expectProjected "references" (.broker .references)
    ((Beam.Broker.Response.success (toJson refsRes)).withDocumentVersion 5) (some (System.FilePath.mk "/repo"))
  requireEq "references TSV"
    (Beam.Mcp.renderProjectedResponse refsProj)
    "v5\nlocations: 10\ntruncated: true\n\n[locations]\npath\trange\nFoo.lean\t2:2-2:6\nBar.lean\t10:0-10:4"

  let emptyGoalsProj ← expectProjected "empty goals" (.broker .goals)
    ((Beam.Broker.Response.success (toJson ({ goals := #[] } : Beam.LSP.Lib.ProofState))).withDocumentVersion 1)
  requireEq "empty goals"
    (Beam.Mcp.renderProjectedResponse emptyGoalsProj)
    "v1\ngoals: 0"

  let closeProj ← expectProjected "close" (.broker .close)
    (Beam.Broker.Response.success (Json.mkObj [("closed", toJson true)]))
  requireEq "close"
    (Beam.Mcp.renderProjectedResponse closeProj)
    "closed: true"

  requireEq "drop workspace notFound"
    (Beam.Mcp.renderDropWorkspace false (some "notFound"))
    "dropped: false\nreason: notFound"

private def checkErrors : IO Unit := do
  let root := some (System.FilePath.mk "/repo")

  -- 1. contentModified / documentVersionMismatch normalizes file:// URI to workspace-relative path
  let versionFailure : Beam.Broker.ResponseFailure := {
    error := {
      code := "contentModified"
      message := "document version mismatch"
      data? := some <| Json.mkObj [
        ("reason", toJson "documentVersionMismatch"),
        ("expectedVersion", toJson 1),
        ("acceptedVersion", toJson 2),
        ("currentVersion", toJson 2),
        ("uri", toJson "file:///repo/CommandA.lean")
      ]
    }
  }
  let versionErr := Beam.Output.OutputError.fromOperationFailure (.broker .runAt) versionFailure
  requireEq "version mismatch normalizes uri to path"
    (Beam.Mcp.renderToolError versionErr root)
    "error: contentModified\nmessage: document version mismatch\nreason: documentVersionMismatch\nexpected_version: 1\naccepted_version: 2\ncurrent_version: 2\npath: CommandA.lean"

  -- 2. syncBarrierIncomplete renders stale_direct_deps as TSV and completion_blocking_diagnostics as diagnostic items
  let blockingDiag : Beam.Broker.SyncBlockingDiagnostic := {
    range := mkRange 0 0 0 12
    severity? := some .error
    message := "unknown module prefix `Dep`"
    saveBlocking := false
    completionBlocking := true
  }
  let staleFailure : Beam.Broker.ResponseFailure := {
    error := {
      code := Beam.Broker.BrokerFailureCode.syncBarrierIncomplete.name
      message := "sync barrier incomplete"
      data? := some <| Json.mkObj [
        ("targetPath", toJson "App/Main.lean"),
        ("staleDirectDeps", Json.arr #[Json.mkObj [
          ("module", toJson "App.Dep"),
          ("path", toJson "App/Dep.lean"),
          ("needsSave", toJson true)
        ]]),
        ("saveDeps", toJson (#["App/Dep.lean"] : Array String)),
        ("completionBlockingDiagnostics", toJson (#[blockingDiag] : Array Beam.Broker.SyncBlockingDiagnostic)),
        ("recoveryPlan", toJson (#[Beam.Broker.RecoveryStep.save "App/Dep.lean", .refresh "App/Main.lean"] : Array Beam.Broker.RecoveryStep))
      ]
    }
  }
  let staleErr := Beam.Output.OutputError.fromOperationFailure (.broker .syncFile) staleFailure
  requireEq "syncBarrierIncomplete renders stale_direct_deps and completion_blocking_diagnostics"
    (Beam.Mcp.renderToolError staleErr root)
    "error: syncBarrierIncomplete\nmessage: sync barrier incomplete\ntarget_path: App/Main.lean\n\n[stale_direct_deps]\nmodule\tpath\tneeds_save\nApp.Dep\tApp/Dep.lean\ttrue\n\n[save_deps]\nApp/Dep.lean\n\n[completion_blocking_diagnostics]\n1:0-1:12: error (completion_blocking)\n  unknown module prefix `Dep`\n\n[recovery_plan]\nlean_save {\"path\":\"App/Dep.lean\"}\nlean_sync {\"path\":\"App/Main.lean\",\"refresh\":true}"

  -- 2b. Noisy lake setup-file / LEAN_PATH output in staleSync is condensed cleanly
  let noisyDiag : Beam.Broker.SyncBlockingDiagnostic := {
    range := mkRange 0 0 0 12
    severity? := some .error
    message := "lake setup-file failed:\ninfo: building App.Dep\ntrace: .> LEAN_PATH=/very/long/path lean App/Dep.lean\nerror: App/Dep.lean:3:0: type mismatch"
    saveBlocking := false
    completionBlocking := true
  }
  let noisyStaleErr := Beam.Output.OutputError.fromOperationFailure (.broker .syncFile) {
    error := {
      code := Beam.Broker.BrokerFailureCode.syncBarrierIncomplete.name
      message := "sync barrier incomplete"
      data? := some <| Beam.Broker.staleSyncErrorData "App/Main.lean" #[] #[noisyDiag]
    }
  }
  let noisyText := Beam.Mcp.renderToolError noisyStaleErr root
  require "noisy lake setup-file strips LEAN_PATH and info lines"
    (!noisyText.contains "LEAN_PATH=" && !noisyText.contains "info: building" &&
      noisyText.contains "error: App/Dep.lean:3:0: type mismatch")

  -- 3. saveImportsChanged renders nested [sync] + list sections
  let sync : Beam.Broker.SyncFileResult := {
    path := "App/Main.lean"
    version := 3
    diagnostics := { counts := {} }
    readiness := { saveReady := true, reason := "ok" }
  }
  let importsFailure : Beam.Broker.ResponseFailure := {
    error := {
      code := "saveImportsChanged"
      message := "imports changed"
      data? := some <| Json.mkObj [
        ("sync", toJson sync),
        ("path", toJson "App/Main.lean"),
        ("changedImports", toJson (#["App.Dep"] : Array String)),
        ("unresolvedImports", toJson (#[] : Array String)),
        ("recoveryPlan", toJson (#[Beam.Broker.RecoveryStep.refresh "App/Main.lean"] : Array Beam.Broker.RecoveryStep))
      ]
    }
  }
  let importsErr := Beam.Output.OutputError.fromOperationFailure (.broker .saveOlean) importsFailure
  requireEq "saveImportsChanged renders nested [sync]"
    (Beam.Mcp.renderToolError importsErr root)
    "error: saveImportsChanged\nmessage: imports changed\npath: App/Main.lean\n\n[changed_imports]\nApp.Dep\n\n[recovery_plan]\nlean_sync {\"path\":\"App/Main.lean\",\"refresh\":true}\n\n[sync]\nv3\nsave_ready: true"

  -- 4. savedDocumentChanged renders compact nested [saved]
  let saved : Beam.Broker.SaveOleanResult := {
    module := "App.Main"
    sourceHash := "cafebabe"
    olean := "/repo/.lake/build/lib/lean/App/Main.olean"
    ilean := "/repo/.lake/build/lib/lean/App/Main.ilean"
    c := "/repo/.lake/build/ir/App/Main.c"
    trace := "/repo/.lake/build/lib/lean/App/Main.trace"
    sync
  }
  let savedChangedFailure : Beam.Broker.ResponseFailure := {
    error := {
      code := "contentModified"
      message := "saved document changed"
      data? := some <| Json.mkObj [
        ("reason", toJson "savedDocumentChanged"),
        ("closed", toJson false),
        ("saved", toJson saved),
        ("currentVersion", toJson 4)
      ]
    }
  }
  let savedChangedErr := Beam.Output.OutputError.fromOperationFailure .closeSave savedChangedFailure
  requireEq "savedDocumentChanged renders compact nested [saved]"
    (Beam.Mcp.renderToolError savedChangedErr root)
    "error: contentModified\nmessage: saved document changed\nreason: savedDocumentChanged\nclosed: false\ncurrent_version: 4\n\n[saved]\nv3\nmodule: App.Main\nsource_hash: cafebabe\ntrace: .lake/build/lib/lean/App/Main.trace\nsave_ready: true"

  -- 5. projection failure on malformed response retains [observed_response] as compact JSON
  match Beam.Output.projectResponseTyped (.broker .saveOlean)
      (Beam.Broker.Response.success (Json.mkObj [("module", toJson "Main")])) root with
  | .ok _ => throw <| IO.userError "expected malformed save response to fail projection"
  | .error err =>
      let text := Beam.Mcp.renderToolError err root
      require "invalidResult includes error code and [observed_response]"
        (text.startsWith "error: invalidResult\n" && (text.splitOn "[observed_response]\n").length == 2)

private def checkTenthsFormatting : IO Unit := do
  for (ticks, expected) in [((0 : Nat), "0"), (5, "0.5"), (10, "1"), (123, "12.3"), (1000, "100")] do
    requireEq s!"formatTenthsMs {ticks}" (Beam.Output.formatTenthsMs ticks) expected
    -- The CLI emits the same value as a JSON number; both surfaces must print it identically.
    requireEq s!"formatTenthsMs {ticks} matches CLI JSON" (Beam.Output.formatTenthsMs ticks)
      (Json.num ⟨ticks, 1⟩).compress

/-- File operations whose options differ must render differently: the options decide what happens to
existing files, so an agent cannot apply the action correctly without them. -/
private def checkResourceOpOptions : IO Unit := do
  let renderOp (change : Lean.Lsp.DocumentChange) : IO String := do
    let todo : Beam.LSP.Todo.TodoResult := {
      uri := "file:///repo/Main.lean"
      version := 1
      range := mkRange 0 0 1 0
      items := #[{
        kind := .codeAction
        range := mkRange 0 0 0 0
        runAtPosition? := some (mkPos 0 0)
        codeAction? := some { title := "File op", edit? := some { documentChanges? := some #[change] } }
      }]
    }
    let proj ← expectProjected "resource op" (.broker .todo)
      (Beam.Broker.Response.success (toJson todo)) (some (System.FilePath.mk "/repo"))
    pure (Beam.Mcp.renderProjectedResponse proj)
  let expectOp (label line : String) (change : Lean.Lsp.DocumentChange) : IO Unit := do
    requireEq label (← renderOp change)
      s!"v1\nitems: 1\n\n[code_actions]\n1:0-1:0: File op\n  resource_op: {line}"
  expectOp "create without options" "create New.lean" (.create { uri := "file:///repo/New.lean" })
  expectOp "create with default options" "create New.lean"
    (.create { uri := "file:///repo/New.lean", options? := some {} })
  expectOp "create overwrite" "create New.lean (overwrite)"
    (.create { uri := "file:///repo/New.lean", options? := some { overwrite := true } })
  expectOp "create ignore existing" "create New.lean (ignore_if_exists)"
    (.create { uri := "file:///repo/New.lean", options? := some { ignoreIfExists := true } })
  let rename : Lean.Lsp.RenameFile := {
    oldUri := "file:///repo/Old.lean"
    newUri := "file:///repo/New.lean"
    options? := some { overwrite := true }
  }
  expectOp "rename overwrite" "rename Old.lean -> New.lean (overwrite)" (.rename rename)
  let delete : Lean.Lsp.DeleteFile := {
    uri := "file:///repo/Gen"
    options? := some { recursive := true, ignoreIfNotExists := true }
  }
  expectOp "delete recursive, ignore missing" "delete Gen (recursive, ignore_if_not_exists)"
    (.delete delete)

/-- A sync error's reason refers to its own receipt, so the shown path is the receipt's path. -/
private def checkSyncErrorReason : IO Unit := do
  let sync : Beam.Broker.SyncFileResult := {
    path := "Main.lean"
    version := 2
    diagnostics := { counts := {} }
    readiness := { saveReady := true, reason := "ok" }
  }
  let data := (Beam.Broker.syncResultErrorData sync).setObjVal! "reason" (toJson "lakeSetupRefused")
    |>.setObjVal! "path" (toJson "Main.lean")
  let failure : Beam.Broker.ResponseFailure := {
    error := { code := "saveUnsupportedSetup", message := "Lake refused", data? := some data }
  }
  match Beam.Output.projectResponseTyped (.broker .saveOlean) (.errorResult failure) none with
  | .ok _ => throw <| IO.userError "sync error: expected a tool error"
  | .error err =>
      requireEq "sync error with reason"
        (Beam.Mcp.renderToolError err)
        "error: saveUnsupportedSetup\nmessage: Lake refused\nreason: lakeSetupRefused\npath: Main.lean\n\n[sync]\nv2\nsave_ready: true"
      requireEq "sync error JSON keeps reason and path together"
        ((err.data?.getD Json.null).compress)
        (Json.mkObj [("path", toJson "Main.lean"), ("reason", toJson "lakeSetupRefused"),
          ("sync", (Json.mkObj [("path", toJson "Main.lean"), ("version", toJson (2 : Nat)),
            ("readiness", Json.mkObj [("save_ready", toJson true)])]))]).compress

def main : IO Unit := do
  checkTsvCell
  checkTenthsFormatting
  checkBeamVersion
  checkSyncAndProgress
  checkSaveReceipt
  checkRunAtAndProfile
  checkTodo
  checkHoverSearchLocationsGoalsCloseDrop
  checkResourceOpOptions
  checkSyncErrorReason
  checkErrors
  IO.println "PASS: beam-mcp-render-test"
