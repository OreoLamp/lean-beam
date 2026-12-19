/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Lean.Elab.Term
import BeamTest.Case
import Beam.Mcp.Render
import BeamTest.Assert
import BeamTest.NativePath

open Lean Lean.Json
open BeamTest.Assert.Pure BeamTest.NativePath

namespace BeamTest.Mcp.RenderTest

/-! MCP text rendering from accepted results and errors. -/

/-- The workspace root of the cases that relativize paths, and URIs and build outputs under it. -/
private def repo := rooted "repo"

private def repoUri (relative : String) : String :=
  System.Uri.pathToUri (repo / relative)

/-- `module`'s build output with extension `ext`, joined as Lake joins it. -/
private def buildOutput (dir : List String) (module ext : String) : String :=
  (dir.foldl (· / ·) (repo / ".lake" / "build") / "SaveSmoke" / s!"{module}.{ext}").toString

private def requireEq (label actual expected : String) : Except String Unit :=
  require s!"{label}:\n--- actual ---\n{actual}\n--- expected ---\n{expected}\n---" (actual == expected)

private def mkPos (line character : Nat) : Lean.Lsp.Position :=
  { line, character }

private def mkRange (sl sc el ec : Nat) : Lean.Lsp.Range :=
  { start := mkPos sl sc, «end» := mkPos el ec }

private def checkTsvCell : Except String Unit := do
  requireEq "plain cell" (Beam.Mcp.tsvCell "Foo/Bar.lean") "Foo/Bar.lean"
  requireEq "windows path unchanged" (Beam.Mcp.tsvCell "C:\\work\\new\\test.lean") "C:\\work\\new\\test.lean"
  requireEq "internal quote unchanged" (Beam.Mcp.tsvCell "foo\"bar") "foo\"bar"
  requireEq "leading quote escaped" (Beam.Mcp.tsvCell "\"quoted\"") "\"\\\"quoted\\\"\""
  requireEq "tab escaped" (Beam.Mcp.tsvCell "a\tb.lean") "\"a\\u0009b.lean\""
  requireEq "newline escaped" (Beam.Mcp.tsvCell "a\nb") "\"a\\nb\""

private def checkBeamVersion : Except String Unit := do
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

private def checkSyncAndProgress : Except String Unit := do
  let cleanSync : Beam.Broker.SyncFileResult := {
    path := "Main.lean"
    version := 3
    diagnostics := { counts := {} }
    readiness := { saveReady := true, reason := "ok" }
  }
  let cleanProj : Beam.Output.ProjectedResponse := {payload := .sync cleanSync}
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
  let dirtySync : Beam.Broker.SyncFileResult := {
    path := "Main.lean"
    version := 4
    diagnostics := {
      counts := { error := 1, warning := 1 }
      items? := some #[warningDiag]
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
  let dirtyProj : Beam.Output.ProjectedResponse := {
    payload := .sync dirtySync, documentProgress? := some endOnlyProgress
  }
  requireEq "dirty sync with end-only progress does not fabricate start=0"
    (Beam.Mcp.renderProjectedResponse dirtyProj)
    "v4\nsave_ready: false\nreason: documentErrors\ncounts: 1 error, 1 warning\nprogress: incomplete (updates=2, range=..25)\n\n[blocking]\n13:4-13:18: error (save_blocking)\n  unknown identifier 'foo'\n\n  expected Nat\n\n[diagnostics]\n5:0-5:5: warning\n  unused variable `x`"

  let startOnly := {cleanProj with documentProgress? := some {
    updates := 2, done := false, rangeStartLine? := some 10
  }}
  requireEq "sync progress with start only"
    (Beam.Mcp.renderProjectedResponse startOnly)
    "v3\nsave_ready: true\nprogress: incomplete (updates=2, range=10..)"

  let both := {cleanProj with documentProgress? := some {
    updates := 5, done := false, rangeStartLine? := some 10, rangeEndLine? := some 42
  }}
  requireEq "sync progress with both lines"
    (Beam.Mcp.renderProjectedResponse both)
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
  let declCompactProj : Beam.Output.ProjectedResponse := {payload := .sync declCompactSync}
  requireEq "compact refreshed sync renders declaration names and headline-only messages"
    (Beam.Mcp.renderProjectedResponse declCompactProj { compactDiagnostics := true })
    "v5\nrefreshed: true\nsave_ready: false\nreason: documentErrors\ncounts: 1 error, 1 warning\n\n[blocking]\n13:4-13:18 in `myTheorem`: error (save_blocking)\n  unknown identifier 'foo' (1 more line)\n\n[diagnostics]\n5:0-5:5 in `myHelper`: warning\n  unused variable `x`"
  -- Compaction is a presentation choice of the caller, not part of the broker result.
  require "the same result renders full messages without the compact presentation"
    ((Beam.Mcp.renderProjectedResponse declCompactProj).contains "  expected Nat")

@[beam_case pure "mcp.render.save-receipt"
    bug "T1-5 N3" "save receipt is compact with workspace-relative trace" in windows]
def checkSaveReceipt : Except String Unit := do
  let sync : Beam.Broker.SyncFileResult := {
    path := "SaveSmoke/B.lean"
    version := 2
    diagnostics := { counts := {} }
    readiness := { saveReady := true, reason := "ok" }
  }
  let saved : Beam.Broker.SaveOleanResult := {
    module := "SaveSmoke.B"
    sourceHash := "deadbeef"
    olean := buildOutput ["lib", "lean"] "B" "olean"
    ilean := buildOutput ["lib", "lean"] "B" "ilean"
    c := buildOutput ["ir"] "B" "c"
    trace := buildOutput ["lib", "lean"] "B" "trace"
    oleanServer? := some (buildOutput ["lib", "lean"] "B" "olean.server")
    ir? := some (buildOutput ["ir"] "B" "ir")
    sync
  }
  let proj : Beam.Output.ProjectedResponse := {payload := .save saved, workspaceRoot? := some repo}
  requireEq "save receipt is compact with workspace-relative trace"
    (Beam.Mcp.renderProjectedResponse proj)
    "v2\nmodule: SaveSmoke.B\nsource_hash: deadbeef\ntrace: .lake/build/lib/lean/SaveSmoke/B.trace\nsave_ready: true"

private def checkRunAtAndProfile : Except String Unit := do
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
  let proj : Beam.Output.ProjectedResponse := {
    documentVersion? := some 6
    payload := .runAt {
      basis? := some .tactic, proofState? := some {goals := #[goal]}, profile? := some profile,
      messages := #[{severity := .information, text := "Nat.add : Nat → Nat → Nat"}]
    }
  }
  requireEq "runAt renders profile top_spans with inner_span, phase_spans, and full raw spans"
    (Beam.Mcp.renderProjectedResponse proj)
    "v6\nsuccess: true\nbasis: tactic\ngoals: 1\n\n[messages]\ninformation:\n  Nat.add : Nat → Nat → Nat\n\n[goals]\n1:\n  case case1\n  n : Nat\n  ⊢ n = n\n\n[profile]\nelapsed_ms: 12.5\ninitial_threshold_ms: 1\ncollapsed_spans: 1\nomitted_from_top: 0\n\n[top_spans]\nspan\tcategory\tduration_ms\ttag\tlabel\tinner_span\tinner_category\tinner_duration_ms\tinner_tag\tinner_label\n0\tElab.definition.value\t12\telab\tdef foo\t1\tKernel\t8\ttypecheck\tsimp\n\n[phase_spans]\nspan\tcategory\tduration_ms\ttag\tlabel\n1\tKernel\t8\ttypecheck\tsimp\n0\tElab.definition.value\t12\telab\tdef foo\n\n[spans]\nspan\tparent\tthread\tstart_ms\tduration_ms\tcategory\ttag\trange\tlabel\n0\t\t0\t0\t12\tElab.definition.value\telab\t1:0-3:5\tdef foo\n1\t0\t0\t2\t8\tKernel\ttypecheck\t2:2-2:8\tsimp"

private def checkTodo : Except String Unit := do
  let docUri := repoUri "Demo.lean"
  let otherUri := repoUri "Other.lean"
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
        .create { uri := repoUri "New.lean" }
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
  let wholeProj : Beam.Output.ProjectedResponse := {payload := .todo todoResult, workspaceRoot? := some repo}
  let wholeText := Beam.Mcp.renderProjectedResponse wholeProj
  requireEq "todo shows failed-tactic goals, marks a missing run_at, and JSON-quotes multiline edits"
    wholeText
    "v2\nitems: 7\n\n[diagnostics]\n2:0-2:5: error\n  type mismatch\n\n4:2-4:9 (run_at none): error\n  simp made no progress\n  h : P\n  ⊢ Q\n\n[holes]\n6:4-6:5:\n  ⊢ P\n\n[sorries]\n9:2-9:7:\n  goal 1:\n    ⊢ P\n\n  goal 2:\n    ⊢ Q\n\n[incomplete_proofs]\n13:0-13:10 (run_at none):\n  ⊢ P\n\n[code_actions]\n3:2-3:7 (run_at 3:7): Try this: refine\n  edit 3:2-3:7 -> \"exact h\"\n  delete 4:0-4:4\n  edit 5:2-5:7 -> \"  intro x\\n  exact x\\n\"\n  edit Other.lean 1:0-1:0 -> \"import Foo\\n\"\n  resource_op: create New.lean\n\n7:0-7:4: Lazy refactor (resolved: false)"

  let emptyTodo : Beam.LSP.Todo.TodoResult := { uri := docUri, version := 2, range := mkRange 0 0 20 0 }
  let emptyTodoProj := {wholeProj with payload := .todo emptyTodo}
  requireEq "empty todo states its count without echoing the request range"
    (Beam.Mcp.renderProjectedResponse emptyTodoProj)
    "v2\nitems: 0"

private def checkHoverSearchLocationsGoalsCloseDrop : Except String Unit := do
  let hover : Lean.Lsp.Hover := {
    contents := { kind := .markdown, value := "```lean\nNat.add : Nat → Nat → Nat\n```" }
    range? := some (mkRange 2 0 2 7)
  }
  let hoverProj : Beam.Output.ProjectedResponse := {payload := .hover (some hover), documentVersion? := some 2}
  requireEq "hover with markdown"
    (Beam.Mcp.renderProjectedResponse hoverProj)
    "v2\nrange: 3:0-3:7\n\n```lean\nNat.add : Nat → Nat → Nat\n```"

  let emptyHoverProj := {hoverProj with payload := .hover none}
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
  let searchProj : Beam.Output.ProjectedResponse := {payload := .search searchRes, documentVersion? := some 3}
  requireEq "search"
    (Beam.Mcp.renderProjectedResponse searchProj)
    "v3\nmatches: 4\ntruncated: true\n\n[hits]\ntheorem Nat.add_comm (Init.Data.Nat.Basic):\n  ∀ (n m : Nat), n + m = m + n\n  doc:\n    Addition is commutative."

  let refsProj : Beam.Output.ProjectedResponse := {
    payload := .references #[
      {path := "Foo.lean", range := mkRange 1 2 1 6},
      {path := "Bar.lean", range := mkRange 9 0 9 4}
    ] 10 true
    documentVersion? := some 5
  }
  requireEq "references TSV"
    (Beam.Mcp.renderProjectedResponse refsProj)
    "v5\nlocations: 10\ntruncated: true\n\n[locations]\npath\trange\nFoo.lean\t2:2-2:6\nBar.lean\t10:0-10:4"

  let emptyGoalsProj : Beam.Output.ProjectedResponse := {payload := .goals {goals := #[]}, documentVersion? := some 1}
  requireEq "empty goals"
    (Beam.Mcp.renderProjectedResponse emptyGoalsProj)
    "v1\ngoals: 0"

  let closeProj : Beam.Output.ProjectedResponse := {payload := .close true}
  requireEq "close"
    (Beam.Mcp.renderProjectedResponse closeProj)
    "closed: true"

  requireEq "drop workspace notFound"
    (Beam.Mcp.renderDropWorkspace false (some "notFound"))
    "dropped: false\nreason: notFound"

private def errorSync : Beam.Broker.SyncFileResult := {
  path := "SaveSmoke/B.lean", version := 3
  diagnostics := { counts := {} }, readiness := { saveReady := true, reason := "ok" }
}

private def errorSaved : Beam.Broker.SaveOleanResult := {
  module := "SaveSmoke.B"
  sourceHash := "cafebabe"
  olean := buildOutput ["lib", "lean"] "B" "olean"
  ilean := buildOutput ["lib", "lean"] "B" "ilean"
  c := buildOutput ["ir"] "B" "c"
  trace := buildOutput ["lib", "lean"] "B" "trace"
  sync := errorSync
}

/-- A completion-blocking error at the file's first line, as Lake's setup failures are reported. -/
private def setupBlocker (message : String) : Beam.Broker.SyncBlockingDiagnostic :=
  { range := mkRange 0 0 0 12, severity? := some .error, message, saveBlocking := false, completionBlocking := true }

private structure ErrorRow where
  name : String
  data : Beam.Output.ErrorData
  /-- The lines after `error:` and `message:`. -/
  rendered : String
  root? : Option System.FilePath := some repo

/-- What an agent reads for each kind of error data: at least one row for every `ErrorData`
constructor (`mcp.render.error.coverage`). File URIs under the workspace root become relative. -/
private def errorRows : Array ErrorRow := #[
  { name := "worker-recovery-sync"
    data := .workerRecovery (.sync (repoUri "Main.lean")) (some (json% {cause: "crash"}))
    rendered := "recovery: sync\npath: Main.lean\n\n[original_data]\n{\"cause\":\"crash\"}" },
  { name := "worker-recovery-backend", data := .workerRecovery .newBackend none, rendered := "recovery: newBackend" },
  { name := "version-mismatch"
    data := .versionMismatch 1 2 (some 2) (some (repoUri "Main.lean"))
    rendered := "reason: documentVersionMismatch\nexpected_version: 1\naccepted_version: 2\ncurrent_version: 2\npath: Main.lean" },
  { name := "document-state"
    data := .documentState "documentClosing" (repoUri "Main.lean") (some 4)
    rendered := "reason: documentClosing\npath: Main.lean\ncurrent_version: 4" },
  { name := "text-hash-mismatch"
    data := .textHashMismatch 11 22 (repoUri "Main.lean")
    rendered := "expected_hash: 11\nactual_hash: 22\npath: Main.lean" },
  -- A sync error's reason refers to its own receipt, so the shown path is the receipt's path.
  { name := "sync-error"
    data := .syncError errorSync (some "lakeSetupRefused")
    rendered := "reason: lakeSetupRefused\npath: SaveSmoke/B.lean\n\n[sync]\nv3\nsave_ready: true" },
  { name := "save-setup"
    data := .saveSetup "dynamicLibraries" "Main.lean", rendered := "reason: dynamicLibraries\npath: Main.lean" },
  { name := "save-imports-changed"
    data := .saveImportsChanged errorSync "SaveSmoke/B.lean" #["App.Dep"] #["App.Gone"] #[.refresh "SaveSmoke/B.lean"]
    rendered := "path: SaveSmoke/B.lean\n\n[changed_imports]\nApp.Dep\n\n[unresolved_imports]\nApp.Gone\n\n[recovery_plan]\nlean_sync {\"path\":\"SaveSmoke/B.lean\",\"refresh\":true}\n\n[sync]\nv3\nsave_ready: true" },
  -- Without a workspace root the receipt keeps its absolute trace.
  { name := "saved-failure", root? := none
    data := .savedFailure errorSaved (some (json% {cause: "close"}))
    rendered := s!"\n[saved]\nv3\nmodule: SaveSmoke.B\nsource_hash: cafebabe\ntrace: {errorSaved.trace}\nsave_ready: true\n\n[original_data]\n\{\"cause\":\"close\"}" },
  { name := "stale-sync"
    data := .staleSync "App/Main.lean" #[{module := "App.Dep", path := "App/Dep.lean", needsSave := true}]
      #["App/Dep.lean"] #[setupBlocker "unknown module prefix `Dep`"] #[.save "App/Dep.lean", .refresh "App/Main.lean"]
    rendered := "target_path: App/Main.lean\n\n[stale_direct_deps]\nmodule\tpath\tneeds_save\nApp.Dep\tApp/Dep.lean\ttrue\n\n[save_deps]\nApp/Dep.lean\n\n[completion_blocking_diagnostics]\n1:0-1:12: error (completion_blocking)\n  unknown module prefix `Dep`\n\n[recovery_plan]\nlean_save {\"path\":\"App/Dep.lean\"}\nlean_sync {\"path\":\"App/Main.lean\",\"refresh\":true}" },
  -- A `lake setup-file` log loses its info and trace lines, then keeps six lines and counts the rest.
  { name := "stale-sync-setup-log"
    data := .staleSync "App/Main.lean" #[] #[] #[setupBlocker <| "\n".intercalate <|
      ["lake setup-file failed:", "info: building App.Dep", "trace: .> LEAN_PATH=/very/long/path lean App/Dep.lean"] ++
        (List.range 7).map fun index => s!"error: App/Dep.lean:{index + 1}:0: type mismatch"] #[]
    rendered := "target_path: App/Main.lean\n\n[completion_blocking_diagnostics]\n1:0-1:12: error (completion_blocking)\n  lake setup-file failed:\n  error: App/Dep.lean:1:0: type mismatch\n  error: App/Dep.lean:2:0: type mismatch\n  error: App/Dep.lean:3:0: type mismatch\n  error: App/Dep.lean:4:0: type mismatch\n  error: App/Dep.lean:5:0: type mismatch\n  ... (4 more lines omitted)" },
  { name := "cleanup-failure"
    data := .cleanupFailure "prepare-save" "failed" (some (json% {code: "timeout"})) (some "job 7") (some "/tmp/helper")
      (some "pipe") (some (json% {ok: false}))
    rendered := "reason: helperCleanupFailed\noperation: prepare-save\noperation_status: failed\nprocess_job: job 7\ntemporary_directory: /tmp/helper\noutput_capture: pipe\n\n[operation_error]\n{\"code\":\"timeout\"}\n\n[operation_response]\n{\"ok\":false}" },
  { name := "unconfirmed-operation"
    data := .unconfirmedOperation true, rendered := "operation_may_have_completed: true" },
  { name := "helper-error"
    data := .helperError (json% {kind: "exit", status: 3}), rendered := "\n[helper_error]\n{\"kind\":\"exit\",\"status\":3}" },
  { name := "observed-response"
    data := .observedResponse (.success (json% {module: "Main"}))
    rendered := "\n[observed_response]\n{\"ok\":true,\"result\":{\"module\":\"Main\"}}" },
  { name := "projection-failure"
    data := .projectionFailure "missing field uri" (json% {reason: "stale"})
    rendered := "projection_error: missing field uri\n\n[original_data]\n{\"reason\":\"stale\"}" },
  { name := "control", data := .control (json% {limit: 8}), rendered := "\n[data]\n{\"limit\":8}" },
  { name := "opaque", data := .opaque (json% {x: 1}), rendered := "\n[original_data]\n{\"x\":1}" },
  -- Explicit null is supplied data, distinct from none.
  { name := "opaque-null", data := .opaque .null, rendered := "original_data: null" }
]

@[beam_cases pure]
def errorCases : Array (Case (Except String Unit)) := errorRows.map fun row =>
  ⟨s!"mcp.render.error.{row.name}", requireEq row.name
    (Beam.Mcp.renderToolError { code := "someCode", message := "what failed", typedData? := some row.data } row.root?)
    s!"error: someCode\nmessage: what failed\n{row.rendered}"⟩

private def savedChanged : Beam.Output.ErrorData := .savedDocumentChanged errorSaved (some 4)

/-- A saved receipt nested in an error relativizes its trace like the save receipt itself. -/
@[beam_case pure "mcp.render.saved-document-changed"
    bug "T1-5 N3" "savedDocumentChanged renders compact nested [saved]" in windows]
def checkSavedDocumentChanged : Except String Unit :=
  requireEq "savedDocumentChanged renders compact nested [saved]"
    (Beam.Mcp.renderToolError
      { code := "contentModified", message := "saved document changed", typedData? := some savedChanged } (some repo))
    "error: contentModified\nmessage: saved document changed\nreason: savedDocumentChanged\nclosed: false\ncurrent_version: 4\n\n[saved]\nv3\nmodule: SaveSmoke.B\nsource_hash: cafebabe\ntrace: .lake/build/lib/lean/SaveSmoke/B.trace\nsave_ready: true"

/-- The names of `ErrorData`'s constructors, in order. -/
elab "error_data_constructors%" : term => do
  let .inductInfo info ← getConstInfo ``Beam.Output.ErrorData | throwError "ErrorData is not an inductive type"
  return toExpr (info.ctors.map (·.getString!))

/-- A new kind of error data needs a row, or an agent meets a text nobody has read. -/
@[beam_case pure "mcp.render.error.coverage"]
def errorCoverage : Except String Unit := do
  let covered := (errorRows.map (·.data)).push savedChanged |>.map (·.ctorIdx)
  let missing := error_data_constructors%.zipIdx.filterMap fun (name, index) =>
    if covered.contains index then none else some name
  require s!"error data without a rendering row: {missing}" missing.isEmpty

/-- MCP recovery steps are tool calls with JSON arguments; only JSON escaping applies to the path. -/
private def checkRecoveryCommands : Except String Unit := do
  requireEq "MCP save step"
    (Beam.Broker.RecoveryStep.save "My Dir/$x'y.lean").toMcpString
    "lean_save {\"path\":\"My Dir/$x'y.lean\"}"
  requireEq "MCP refresh step requests refresh: true"
    (Beam.Broker.RecoveryStep.refresh "My Dir/\"q\".lean").toMcpString
    "lean_sync {\"path\":\"My Dir/\\\"q\\\".lean\",\"refresh\":true}"

/-- File operations whose options differ must render differently: the options decide what happens to
existing files, so an agent cannot apply the action correctly without them. -/
private def checkResourceOpOptions : Except String Unit := do
  let renderOp (change : Lean.Lsp.DocumentChange) : String :=
    let todo : Beam.LSP.Todo.TodoResult := {
      uri := repoUri "Main.lean"
      version := 1
      range := mkRange 0 0 1 0
      items := #[{
        kind := .codeAction
        range := mkRange 0 0 0 0
        runAtPosition? := some (mkPos 0 0)
        codeAction? := some { title := "File op", edit? := some { documentChanges? := some #[change] } }
      }]
    }
    Beam.Mcp.renderProjectedResponse {payload := .todo todo, workspaceRoot? := some repo}
  let expectOp (label line : String) (change : Lean.Lsp.DocumentChange) : Except String Unit := do
    requireEq label (renderOp change)
      s!"v1\nitems: 1\n\n[code_actions]\n1:0-1:0: File op\n  resource_op: {line}"
  expectOp "create without options" "create New.lean" (.create { uri := repoUri "New.lean" })
  expectOp "create with default options" "create New.lean"
    (.create { uri := repoUri "New.lean", options? := some {} })
  expectOp "create overwrite" "create New.lean (overwrite)"
    (.create { uri := repoUri "New.lean", options? := some { overwrite := true } })
  expectOp "create ignore existing" "create New.lean (ignore_if_exists)"
    (.create { uri := repoUri "New.lean", options? := some { ignoreIfExists := true } })
  let rename : Lean.Lsp.RenameFile := {
    oldUri := repoUri "Old.lean"
    newUri := repoUri "New.lean"
    options? := some { overwrite := true }
  }
  expectOp "rename overwrite" "rename Old.lean -> New.lean (overwrite)" (.rename rename)
  let delete : Lean.Lsp.DeleteFile := {
    uri := repoUri "Gen"
    options? := some { recursive := true, ignoreIfNotExists := true }
  }
  expectOp "delete recursive, ignore missing" "delete Gen (recursive, ignore_if_not_exists)"
    (.delete delete)

/-- One case per renderer, so a failure in one does not hide another. -/
@[beam_cases pure]
def renderCases : Array (Case (Except String Unit)) := #[
  ⟨"mcp.render.tsv-cell", checkTsvCell⟩,
  ⟨"mcp.render.beam-version", checkBeamVersion⟩,
  ⟨"mcp.render.sync-and-progress", checkSyncAndProgress⟩,
  ⟨"mcp.render.run-at-and-profile", checkRunAtAndProfile⟩,
  ⟨"mcp.render.todo", checkTodo⟩,
  ⟨"mcp.render.hover-search-locations-goals-close-drop", checkHoverSearchLocationsGoalsCloseDrop⟩,
  ⟨"mcp.render.resource-op-options", checkResourceOpOptions⟩,
  ⟨"mcp.render.recovery-commands", checkRecoveryCommands⟩
]

end BeamTest.Mcp.RenderTest
