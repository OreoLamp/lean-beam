/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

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

private def checkErrors : Except String Unit := do
  let root := some repo

  -- 1. contentModified / documentVersionMismatch normalizes file:// URI to workspace-relative path
  let versionErr : Beam.Output.OutputError := {
    code := "contentModified", message := "document version mismatch",
    typedData? := some (.versionMismatch 1 2 (some 2) (some (repoUri "CommandA.lean")))
  }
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
  let staleErr : Beam.Output.OutputError := {
    code := "syncBarrierIncomplete", message := "sync barrier incomplete"
    typedData? := some (.staleSync "App/Main.lean"
      #[{module := "App.Dep", path := "App/Dep.lean", needsSave := true}]
      #["App/Dep.lean"] #[blockingDiag] #[.save "App/Dep.lean", .refresh "App/Main.lean"])
  }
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
  let noisyStaleErr := {staleErr with
    typedData? := some (.staleSync "App/Main.lean" #[] #[] #[noisyDiag] #[])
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
  let importsErr : Beam.Output.OutputError := {
    code := "saveImportsChanged", message := "imports changed",
    typedData? := some (.saveImportsChanged sync "App/Main.lean" #["App.Dep"] #[] #[.refresh "App/Main.lean"])
  }
  requireEq "saveImportsChanged renders nested [sync]"
    (Beam.Mcp.renderToolError importsErr root)
    "error: saveImportsChanged\nmessage: imports changed\npath: App/Main.lean\n\n[changed_imports]\nApp.Dep\n\n[recovery_plan]\nlean_sync {\"path\":\"App/Main.lean\",\"refresh\":true}\n\n[sync]\nv3\nsave_ready: true"

  let malformed : Beam.Output.OutputError := {
    code := "invalidResult", message := "malformed save receipt",
    typedData? := some (.observedResponse (.success (json% {module: "Main"})))
  }
  requireEq "invalidResult includes observed response as compact JSON"
    (Beam.Mcp.renderToolError malformed root)
    "error: invalidResult\nmessage: malformed save receipt\n\n[observed_response]\n{\"ok\":true,\"result\":{\"module\":\"Main\"}}"

/-- A saved receipt nested in an error relativizes its trace like the save receipt itself. -/
@[beam_case pure "mcp.render.saved-document-changed"
    bug "T1-5 N3" "savedDocumentChanged renders compact nested [saved]" in windows]
def checkSavedDocumentChanged : Except String Unit := do
  let sync : Beam.Broker.SyncFileResult := {
    path := "SaveSmoke/B.lean"
    version := 3
    diagnostics := { counts := {} }
    readiness := { saveReady := true, reason := "ok" }
  }
  let saved : Beam.Broker.SaveOleanResult := {
    module := "SaveSmoke.B"
    sourceHash := "cafebabe"
    olean := buildOutput ["lib", "lean"] "B" "olean"
    ilean := buildOutput ["lib", "lean"] "B" "ilean"
    c := buildOutput ["ir"] "B" "c"
    trace := buildOutput ["lib", "lean"] "B" "trace"
    sync
  }
  let savedChangedErr : Beam.Output.OutputError := {
    code := "contentModified", message := "saved document changed",
    typedData? := some (.savedDocumentChanged saved (some 4))
  }
  requireEq "savedDocumentChanged renders compact nested [saved]"
    (Beam.Mcp.renderToolError savedChangedErr (some repo))
    "error: contentModified\nmessage: saved document changed\nreason: savedDocumentChanged\nclosed: false\ncurrent_version: 4\n\n[saved]\nv3\nmodule: SaveSmoke.B\nsource_hash: cafebabe\ntrace: .lake/build/lib/lean/SaveSmoke/B.trace\nsave_ready: true"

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

/-- A sync error's reason refers to its own receipt, so the shown path is the receipt's path. -/
private def checkSyncErrorReason : Except String Unit := do
  let sync : Beam.Broker.SyncFileResult := {
    path := "Main.lean"
    version := 2
    diagnostics := { counts := {} }
    readiness := { saveReady := true, reason := "ok" }
  }
  let error : Beam.Output.OutputError := {
    code := "saveUnsupportedSetup", message := "Lake refused",
    typedData? := some (.syncError sync (some "lakeSetupRefused"))
  }
  requireEq "sync error with reason" (Beam.Mcp.renderToolError error)
    "error: saveUnsupportedSetup\nmessage: Lake refused\nreason: lakeSetupRefused\npath: Main.lean\n\n[sync]\nv2\nsave_ready: true"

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
  ⟨"mcp.render.sync-error-reason", checkSyncErrorReason⟩,
  ⟨"mcp.render.errors", checkErrors⟩,
  ⟨"mcp.render.recovery-commands", checkRecoveryCommands⟩
]

end BeamTest.Mcp.RenderTest
