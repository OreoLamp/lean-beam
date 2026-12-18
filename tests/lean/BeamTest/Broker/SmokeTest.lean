/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Broker.Protocol
import BeamTest.Fixtures.TodoFixture
import BeamTest.Fixture
import BeamTest.Assert
import BeamTest.Broker.WorkerFixture

open Lean Beam.Broker BeamTest.Assert BeamTest.Fixture BeamTest.Broker.ClientUtil BeamTest.Broker.ProcessUtil

namespace BeamTest.Broker.SmokeTest

private def copyScenarioFile (relative : String) (root : System.FilePath) : IO Unit := do
  let source ← IO.FS.readFile ((← repoRoot) / "tests" / "scenario" / "docs" / relative)
  IO.FS.writeFile (root / "Main.lean") source

@[beam_case inprocess "broker.lean.error-only-sync" needs "lean-worker"
    bug "T1-5 N2" "error-only sync streams its diagnostic" in windows]
def errorOnlySync : IO Unit := WorkerFixture.withWorkerRuntime "lean-error-only" (fun root => do
  IO.FS.writeFile (root / "Main.lean") "def brokenValue : Nat := \"broken\"\n"
  ) fun _ server => do
    let (response, progress, diagnostics) ← WorkerFixture.callWithStream server {
      payload := .syncFile { path := "Main.lean" }
    }
    let payload ← requireResponseResult "response" response
    let verdict ← requireSyncFileResult "error-only sync" payload
    require "real Lean error blocks save" (!verdict.readiness.saveReady)
    requireEq "one located error and no command message is one blocker"
      (verdict.readiness.blockingErrorCount, verdict.readiness.blockingDiagnostics.size,
        verdict.readiness.blockingMessages.size, verdict.diagnostics.counts)
      (1, 1, 0, { error := 1 })
    require "error-only sync completes file progress" ((← requireFileProgress "error-only sync" response).done)
    require "error-only sync emits terminal progress" (progress.back?.map (·.done) == some true)
    require s!"error-only sync streams its diagnostic: {diagnostics.map (·.path)}"
      (diagnostics.any (fun item => item.path == "Main.lean" && item.severity? == some .error))
    require "error-only sync does not stream non-error diagnostics"
      (diagnostics.all (·.severity? == some .error))

/-- `#guard_msgs` consumes what `IO.eprintln` prints: nothing is counted or streamed. -/
@[beam_case inprocess "broker.lean.guard-msgs-captures-stderr" needs "lean-worker"]
def guardMsgsCapturesStderr : IO Unit := WorkerFixture.withWorkerRuntime "lean-guard-msgs-stderr" (fun root => do
  IO.FS.writeFile (root / "Main.lean") <|
    "/--\ninfo: stderr from IO.eprintln\n---\ninfo: true\n-/\n#guard_msgs in\n" ++
    "#eval do\n  IO.eprintln \"stderr from IO.eprintln\"\n  pure true\n"
  ) fun _ server => do
    let (response, progress, diagnostics) ← WorkerFixture.callWithStream server {
      payload := .syncFile { path := "Main.lean", diagnosticScope? := some .all }
    }
    let verdict ← requireSyncFileResult "guard_msgs stderr sync" (← requireResponseResult "response" response)
    require "a guarded stderr message leaves the file save-ready"
      (verdict.readiness.saveReady && verdict.readiness.reason == "ok" &&
        verdict.readiness.blockingErrorCount == 0)
    require "a guarded stderr message is not counted" (verdict.diagnostics.counts == {})
    require "guard_msgs sync completes file progress" (progress.back?.map (·.done) == some true)
    require "a guarded stderr message is not streamed, even at the all scope" diagnostics.isEmpty

/-- A real unused-variable warning is counted and does not block saving; only the `all`
diagnostic scope streams it. -/
@[beam_case inprocess "broker.lean.warning-only-sync" needs "lean-worker"
    bug "T1-5 N2" "the all scope streams the warning once" in windows]
def warningOnlySync : IO Unit := WorkerFixture.withWorkerRuntime "lean-warning-only" (fun root => do
  let source := "def bVal : Nat := 1\n\nset_option linter.unusedVariables true in\n" ++
    "theorem warnOnly (n : Nat) : True := by\n  trivial\n"
  IO.FS.writeFile (root / "Default.lean") source
  IO.FS.writeFile (root / "All.lean") source
  ) fun _ server => do
    for (path, scope?) in [("Default.lean", none), ("All.lean", some DiagnosticScope.all)] do
      let (response, progress, diagnostics) ← WorkerFixture.callWithStream server {
        payload := .syncFile { path, diagnosticScope? := scope? }
      }
      let verdict ← requireSyncFileResult s!"warning-only sync of {path}" (← requireResponseResult "response" response)
      require s!"{path}: the warning is counted exactly" (verdict.diagnostics.counts ==
        { warning := 1 })
      require s!"{path}: a warning leaves the file save-ready"
        (verdict.readiness.saveReady && verdict.readiness.blockingErrorCount == 0)
      require s!"{path}: the sync result carries no diagnostic items" verdict.diagnostics.items?.isNone
      require s!"{path}: warning-only sync completes file progress" (progress.back?.map (·.done) == some true)
      match scope? with
      | none =>
          require s!"{path}: the default scope does not stream the warning" diagnostics.isEmpty
      | some _ =>
          require s!"{path}: the all scope streams the warning once, without blocking: \
              {diagnostics.map (·.path)}"
            (diagnostics.size == 1 && diagnostics.all fun item =>
              item.path == path && item.severity? == some .warning &&
                item.message.contains "`n`" && !item.completionBlocking)

@[beam_case inprocess "broker.lean.interactive-only-diagnostic" needs "lean-worker"]
def interactiveOnlyDiagnostic : IO Unit := WorkerFixture.withWorkerRuntime "lean-interactive-diagnostic"
    (copyScenarioFile "InteractiveOnlyDiagnostic.lean") fun _ server => do
  let (response, progress, diagnostics) ← WorkerFixture.callWithStream server {
    payload := .syncFile { path := "Main.lean" }
  }
  let payload ← requireResponseResult "response" response
  let verdict ← requireSyncFileResult "interactive-only sync" payload
  require "interactive error blocks saving" (!verdict.readiness.saveReady)
  requireEq "the interactive error is one located blocker, without a command-message duplicate"
    (verdict.readiness.blockingErrorCount, verdict.readiness.blockingDiagnostics.size,
      verdict.readiness.blockingMessages.size, verdict.diagnostics.counts)
    (1, 1, 0, { error := 1 })
  require "interactive error completes progress" (progress.back?.map (·.done) == some true)
  require "interactive error reaches the broker stream"
    (diagnostics.any (fun item => item.message.contains "interactive-only diagnostic"))

@[beam_case inprocess "broker.lean.reported-only-diagnostic" needs "lean-worker"]
def reportedOnlyDiagnostic : IO Unit := WorkerFixture.withWorkerRuntime "lean-reported-diagnostic"
    (copyScenarioFile "ReportedOnlyError.lean") fun _ server => do
  let (response, progress, diagnostics) ← WorkerFixture.callWithStream server {
    payload := .syncFile { path := "Main.lean" }
  }
  let payload ← requireResponseResult "response" response
  let verdict ← requireSyncFileResult "reported-only sync" payload
  require "already-reported snapshot error does not block saving" verdict.readiness.saveReady
  require "already-reported snapshot error leaves no blocking count"
    (verdict.readiness.blockingErrorCount == 0)
  require "already-reported snapshot error leaves clean reason"
    (verdict.readiness.reason == "ok")
  require "reported-only diagnostic completes progress" (progress.back?.map (·.done) == some true)
  require "reported-only diagnostic is not streamed" diagnostics.isEmpty

@[beam_case inprocess "broker.lean.todo-then-sync-diagnostic-summary" needs "lean-worker"]
def todoThenSyncDiagnosticSummary : IO Unit := WorkerFixture.withWorkerRuntime "lean-todo-sync-summary"
    (copyScenarioFile "InteractiveOnlyDiagnostic.lean") fun _ server => do
  let todo ← requireResponseResult "todo" (← WorkerFixture.call server (.todo {
    path := "Main.lean", kinds? := some #[.diagnostic]
  }))
  let todo : Beam.LSP.Todo.TodoResult ← IO.ofExcept <| fromJson? todo
  require "todo observes the interactive-only diagnostic"
    (todo.items.any (fun item => item.kind == .diagnostic &&
      item.severity? == some .error &&
      item.message?.map (·.contains "interactive-only diagnostic") == some true))
  let sync ← requireResponseResult "syncFile" (← WorkerFixture.call server (.syncFile { path := "Main.lean" }))
  let verdict ← requireSyncFileResult "todo-warmed sync" sync
  require "todo-warmed sync keeps the diagnostic blocking" (!verdict.readiness.saveReady)
  requireEq "todo-warmed sync counts the one diagnostic once"
    (verdict.readiness.blockingErrorCount, verdict.diagnostics.counts) (1, { error := 1 })

@[beam_case inprocess "broker.lean.update-and-reject-stale-version" needs "lean-worker"]
def updateAndRejectStaleVersion : IO Unit := WorkerFixture.withWorkerRuntime "lean-update-version" (fun root => do
  let path := root / "Main.lean"
  IO.FS.writeFile path "def updateValue : Nat := 1\n"
  ) fun root server => do
    let first ← requireResponseResult "updateFile" (← WorkerFixture.call server (.updateFile { path := "Main.lean" }))
    let first ← requireUpdateFileResult "initial disk update" first
    require "initial update assigns version 1" (first.version == 1 && first.changed)
    IO.FS.writeFile (root / "Main.lean") "def updateValue : Nat := 2\n"
    let changed ← requireResponseResult "updateFile" (← WorkerFixture.call server (.updateFile { path := "Main.lean" }))
    let changed ← requireUpdateFileResult "changed disk update" changed
    require "disk update advances accepted version" (changed.version == 2 && changed.changed)
    let stale ← WorkerFixture.call server (.runAt {
      path := "Main.lean", version? := some first.version, line := 0, character := 0, text := "#check Nat"
    })
    expectVersionMismatch "stale run_at" stale 1 2

    IO.FS.writeFile (root / "Main.lean") "def updateValue : Nat := 3\n"
    let observed ← WorkerFixture.call server (.hover {
      path := "Main.lean", version? := some 2, line := 0, character := 0
    })
    expectVersionMismatch "unannounced source edit" observed 2 3 (observedDiskChange := true)

@[beam_case inprocess "broker.lean.todo-resolve-and-reject-stale" needs "lean-worker"]
def todoResolveAndRejectStale : IO Unit := WorkerFixture.withWorkerRuntime "lean-todo-resolve"
    copySaveProjectFixture fun _ server => do
  let path := "TodoCodeActionSmoke.lean"
  let versioned ← requireResponseResult "updateFile" (← WorkerFixture.call server (.updateFile { path }))
  let update ← requireUpdateFileResult "todo fixture update" versioned
  let todo ← requireResponseResult "todo" (← WorkerFixture.call server (.todo {
    path, version? := some update.version,
    range? := some (.chars {
      start := { line := BeamTest.Fixtures.TodoFixture.codeActionLine,
                 character := BeamTest.Fixtures.TodoFixture.codeActionStartCharacter },
      «end» := { line := BeamTest.Fixtures.TodoFixture.codeActionLine,
                 character := BeamTest.Fixtures.TodoFixture.codeActionEndCharacter }
    }),
    kinds? := some #[.codeAction]
  }))
  let todo : Beam.LSP.Todo.TodoResult ← IO.ofExcept <| fromJson? todo
  let actions := todo.items.filterMap (·.codeAction?)
  require "todo produces exactly one resolvable code action" (actions.size == 1)
  let some action := actions[0]? | throw <| IO.userError "todo code action disappeared"
  let resolvedJson ← requireResponseResult "codeActionResolve" (← WorkerFixture.call server (.codeActionResolve {
    path, version? := some update.version, codeAction := action
  }))
  let resolved : CodeActionResolveResult ← IO.ofExcept <| fromJson? resolvedJson
  require "resolve returns its accepted version" (resolved.version == update.version)
  require "resolve preserves title" (resolved.codeAction.title == action.title)
  require "resolve supplies an edit" resolved.codeAction.edit?.isSome
  let stale ← WorkerFixture.call server (.codeActionResolve {
    path, version? := some 0, codeAction := action
  })
  discard <| requireErrorCode "stale" "contentModified" stale

@[beam_case inprocess "broker.lean.references-after-update" needs "lean-worker"]
def referencesAfterUpdate : IO Unit :=
  WorkerFixture.withWorkerRuntime "lean-reference-index" (fun _ => pure ()) fun root server => do
    let body := "def referenceTarget : Nat := 0\ndef referenceUse : Nat := referenceTarget + 1\n"
    for (source, version, lines) in #[(body, 1, #[0, 1]), ("-- shifted\n" ++ body, 2, #[1, 2])] do
      IO.FS.writeFile (root / "Main.lean") source
      let updated ← requireResponseResult "updateFile" (← WorkerFixture.call server (.updateFile { path := "Main.lean" }))
      let update ← requireUpdateFileResult "reference fixture update" updated
      require "reference fixture accepted the edit" (update.version == version)
      let response ← requireResponseResult "references" (← WorkerFixture.call server (.references {
        path := "Main.lean", version? := some version, line := version - 1, character := 5,
        includeDeclaration? := some true
      }))
      let result : ReferencesResult ← IO.ofExcept <| fromJson? response
      let actual := result.locations.map (·.range.start.line)
      require s!"version {version} references: expected {lines}, got {actual}" (actual == lines)

@[beam_case inprocess "broker.lean.search-stamps-version-and-honors-limit" needs "lean-worker"]
def searchStampsVersionAndHonorsLimit : IO Unit := WorkerFixture.withWorkerRuntime "lean-search" (fun root => do
  IO.FS.writeFile (root / "Main.lean") <| String.intercalate "\n" [
    "def workerSearchSampleAlpha : Nat := 1",
    "def workerSearchSampleBeta : Nat := 2",
    "def workerSearchSampleGamma : Nat := 3",
    ""
  ]
  ) fun _ server => do
    discard <| requireResponseResult "syncFile" (← WorkerFixture.call server (.syncFile { path := "Main.lean" }))
    let searchResponse ← WorkerFixture.call server (.search {
      path := "Main.lean", query := "workerSearchSample", limit? := some 2
    })
    let search : Beam.LSP.Search.Result ← IO.ofExcept <| fromJson? (← requireResponseResult "searchResponse" searchResponse)
    require "versionless search carries the accepted document version"
      (searchResponse.documentVersion? == some 1)
    let names := search.hits.map (·.name)
    require s!"search should return two distinct fixture declarations, got {names}" (
      names.size == 2 && names[0]? != names[1]? &&
      names.all (#["workerSearchSampleAlpha", "workerSearchSampleBeta", "workerSearchSampleGamma"].contains ·))

end BeamTest.Broker.SmokeTest
