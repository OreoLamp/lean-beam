/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.Protocol
import Beam.LSP.Save
import BeamTest.Broker.ClientUtil
import BeamTest.Fixture
import BeamTest.Broker.WorkerFixture
import Lean

open Lean

namespace BeamTest.Broker.SaveStreamTest

open BeamTest.Fixture BeamTest.Broker.ClientUtil
open BeamTest.Assert (require)

private def expectNoTrackedLeanDoc (payload : Json) (path : String) : IO Unit := do
  let session ← IO.ofExcept <| payload.getObjVal? "session"
  let files ← IO.ofExcept <| session.getObjVal? "files"
  let .arr files := files
    | throw <| IO.userError s!"expected open_docs session.files array, got {files.compress}"
  for file in files do
    let trackedPath ← IO.ofExcept <| file.getObjValAs? String "path"
    if trackedPath == path then
      throw <| IO.userError s!"expected {path} to be closed, but it is still tracked in {(toJson files).compress}"

private def expectSyncVerdict
    (label : String)
    (payload : Json)
    (expectedVersion : Nat)
    (expectedSaveReady : Bool) : IO Beam.Broker.SyncFileResult := do
  let syncJson ← IO.ofExcept <| payload.getObjVal? "sync"
  let sync ← requireSyncFileResult label syncJson
  if sync.version != expectedVersion then
    throw <| IO.userError
      s!"expected {label} sync.version = {expectedVersion}, got {(toJson sync).compress}"
  if sync.readiness.saveReady != expectedSaveReady then
    throw <| IO.userError
      s!"expected {label} sync.readiness.saveReady = {expectedSaveReady}, got {(toJson sync).compress}"
  pure sync

private def expectErrorSyncVerdict
    (label : String)
    (error : Beam.Broker.Error)
    (expectedSaveReady : Bool) : IO Beam.Broker.SyncFileResult := do
  let some data := error.data?
    | throw <| IO.userError s!"expected {label} error.data.sync"
  let syncJson ← IO.ofExcept <| data.getObjVal? "sync"
  let sync ← requireSyncFileResult label syncJson
  if sync.readiness.saveReady != expectedSaveReady then
    throw <| IO.userError
      s!"expected {label} sync.readiness.saveReady = {expectedSaveReady}, got {(toJson sync).compress}"
  pure sync

@[beam_case inprocess "broker.save-verdict.crlf-sync-save-replay" needs "lean-worker"]
def crlfSyncSaveReplay : IO Unit := WorkerFixture.withWorkerRuntime "crlf-save-replay"
    (fun root => copySaveProjectFixture root) fun root server => do
  let source := root / "SaveSmoke" / "B.lean"
  let crlf := "def bVal : Nat := 42\r\n"
  IO.FS.writeFile source crlf
  do
    let synced ← WorkerFixture.call server (.syncFile { path := "SaveSmoke/B.lean" })
    let result ← requireSyncFileResult "CRLF sync" (← requireResponseResult "synced" synced)
    unless result.readiness.saveReady && (← requireFileProgress "CRLF sync" synced).done do
      throw <| IO.userError s!"expected CRLF sync to complete and permit save: {(toJson result).compress}"
    discard <| requireResponseResult "saveOlean" (← WorkerFixture.call server (.saveOlean { path := "SaveSmoke/B.lean" }))
    unless (← IO.FS.readBinFile source) == crlf.toUTF8 do
      throw <| IO.userError "CRLF sync/save rewrote source bytes"
    -- The copied fixture may declare an older release; replay must use the broker's compiler.
    let replay ← WorkerFixture.runLake root #["--no-cache", "-v", "build", "SaveSmoke.B"]
    let output := replay.stdout ++ replay.stderr
    unless replay.exitCode == 0 && output.contains "Replayed SaveSmoke.B" &&
        !output.contains "Built SaveSmoke.B" do
      throw <| IO.userError s!"Lake did not replay the CRLF checkpoint:\n{output}"
    unless (← IO.FS.readBinFile source) == crlf.toUTF8 do
      throw <| IO.userError "Lake replay rewrote CRLF source bytes"

/-- Bytes of every `SaveSmoke/ModuleB.*` artifact Lake wrote, including its trace. -/
private def moduleBArtifacts (root : System.FilePath) : IO (Array (String × ByteArray)) := do
  let mut family := #[]
  for directory in [root / ".lake/build/lib/lean/SaveSmoke", root / ".lake/build/ir/SaveSmoke"] do
    if ← directory.pathExists then
      for entry in (← directory.readDir).qsort (fun a b => a.fileName < b.fileName) do
        if entry.fileName.startsWith "ModuleB." then
          family := family.push (entry.path.toString, ← IO.FS.readBinFile entry.path)
  pure family

/-- The deferred-compilation refusal blocks, and no blocking message offers a build without the
cleanup procedure (`broker.save.lake-build-recovery-wording` owns the wording of each refusal). -/
private def requireDeferredCompilationBlocks (label : String) (readiness : Beam.Broker.SyncResultReadiness) :
    IO Unit := do
  let messages := readiness.blockingMessages.map (·.message)
  unless messages.contains Beam.LSP.Save.deferredCompilationMessage do
    throw <| IO.userError s!"{label}: the deferred-compilation refusal does not block: {messages}"
  for message in messages do
    if message.contains "lake build" && !message.endsWith Beam.externalLakeBuildProcedure then
      throw <| IO.userError s!"{label}: a build is offered before session cleanup: {message}"

/-- Deferred compilation refuses save and close-save without replacing the prior artifacts. -/
private def deferredSaveRefused (stem : String) (deferral : System.FilePath → IO String) : IO Unit := do
  let family ← IO.mkRef #[]
  WorkerFixture.withWorkerRuntime stem (fun root => do
      copySaveProjectFixture root
      -- A complete prior artifact family from ordinary compilation, before any document opens.
      WorkerFixture.lake root #["--no-cache", "build", "SaveSmoke/ModuleB.lean"]
      let artifacts ← moduleBArtifacts root
      unless artifacts.any (·.1.endsWith ".trace") do
        throw <| IO.userError s!"prior ModuleB build left no trace: {artifacts.map (·.1)}"
      family.set artifacts
      IO.FS.writeFile (root / "SaveSmoke/ModuleB.lean")
        ((← deferral root) ++ "@[noinline] public def moduleBVal : Nat := 2\n"))
    fun root server => do
  let synced ← requireResponseResult "syncFile" (← WorkerFixture.call server (.syncFile { path := "SaveSmoke/ModuleB.lean" }))
  let sync ← requireSyncFileResult s!"{stem} sync" synced
  unless !sync.readiness.saveReady && sync.readiness.reason == "deferredCompilation" &&
      sync.diagnostics.counts.error == 0 do
    throw <| IO.userError s!"{stem}: sync did not report deferred compilation: {(toJson sync).compress}"
  requireDeferredCompilationBlocks s!"{stem} sync" sync.readiness
  for payload in #[Beam.Broker.RequestPayload.saveOlean { path := "SaveSmoke/ModuleB.lean" },
      .close { path := "SaveSmoke/ModuleB.lean", saveArtifacts? := some true }] do
    let response ← WorkerFixture.call server payload
    discard <| requireErrorCode "response" "saveUnsupportedSetup" response
    let some error := response.error? | throw <| IO.userError s!"{stem}: expected a save refusal"
    unless error.message == Beam.LSP.Save.deferredCompilationMessage do
      throw <| IO.userError s!"{stem}: the refusal is not the deferred-compilation refusal: {error.message}"
    let verdict ← expectErrorSyncVerdict s!"{stem} refusal" error false
    requireDeferredCompilationBlocks s!"{stem} refusal" verdict.readiness
    unless (← moduleBArtifacts root) == (← family.get) do
      throw <| IO.userError s!"{stem}: a refused save replaced the prior ModuleB artifacts or trace"

@[beam_case inprocess "broker.save-verdict.deferred-lake-option" needs "lean-worker"]
def deferredSaveLakeOption : IO Unit :=
  deferredSaveRefused "deferred-save-lake-option" fun root => do
    -- A Lake option configures the server as well as the pending declarations.
    IO.FS.writeFile (root / "lakefile.toml") <|
      (← IO.FS.readFile (root / "lakefile.toml")).replace "[[lean_lib]]"
        "[leanOptions]\ncompiler.postponeCompile = true\n\n[[lean_lib]]"
    pure "module\n\n"

@[beam_case inprocess "broker.save-verdict.deferred-scoped-option" needs "lean-worker"]
def deferredSaveScopedOption : IO Unit :=
  deferredSaveRefused "deferred-save-scoped-option" fun _ =>
    pure "module\n\nset_option compiler.postponeCompile true in\n"

@[beam_case inprocess "broker.save-verdict.unsupported-setup-sync-verdict" needs "lean-worker"
    bug "T1-5 N3" "unsupported save lost helper failure data" in windows]
def unsupportedSetupSyncVerdict : IO Unit := WorkerFixture.withWorkerRuntime "unsupported-save-setup"
    (fun root => copySaveProjectFixture root) fun root server => do
  IO.FS.writeFile (root / "lakefile.toml") <| String.intercalate "\n" [
    "name = \"SaveSmoke\"",
    "moreLeanArgs = [\"-Dweak.batchOnlySetup=true\"]",
    "[[lean_lib]]",
    "name = \"SaveSmoke\"",
    ""
  ]
  writeSaveWarningFile root "-- unsupported setup"
  do
    let requests : Array Beam.Broker.RequestPayload := #[
      .saveOlean { path := "SaveSmoke/B.lean", diagnosticScope? := some .all },
      .close {
        path := "SaveSmoke/B.lean"
        saveArtifacts? := some true
        diagnosticScope? := some .all
      }
    ]
    for payload in requests do
      let (response, _, _) ← WorkerFixture.callWithStream server { payload }
      discard <| requireErrorCode "response" "saveUnsupportedSetup" response
      let some error := response.error?
        | throw <| IO.userError "expected unsupported save error"
      let verdict ← expectErrorSyncVerdict "unsupported save setup" error true
      unless verdict.diagnostics.counts.warning > 0 && verdict.diagnostics.counts.error == 0 do
        throw <| IO.userError s!"unsupported save lost sync diagnostics: {(toJson verdict).compress}"
      unless (← requireFileProgress "unsupported save setup" response).done do
        throw <| IO.userError "unsupported save lost completed progress"
      let some data := error.data?
        | throw <| IO.userError "unsupported save lost error data"
      unless (← IO.ofExcept <| data.getObjValAs? String "path") == "SaveSmoke/B.lean" &&
          (← IO.ofExcept <| data.getObjValAs? String "reason") ==
            "Lake module uses batch-only moreLeanArgs" do
        throw <| IO.userError s!"unsupported save lost helper failure data: {data.compress}"
      let opened ← requireResponseResult "WorkerFixture" (← WorkerFixture.callRequest server {
        Beam.Broker.Request.openDocs with workspaceId? := some testWorkspaceId
      })
      let session ← IO.ofExcept <| opened.getObjVal? "session"
      let files ← IO.ofExcept <| session.getObjValAs? (Array Json) "files"
      unless files.any (fun file =>
          match file.getObjValAs? String "path" with
          | .ok path => path == "SaveSmoke/B.lean"
          | .error _ => false) do
        throw <| IO.userError "unsupported save closed its document"

/-- Run one `save_olean` of the warning-only `SaveSmoke/B.lean` in a fresh worker runtime. -/
private def saveWarningOnly (stem : String) (scope? : Option Beam.Broker.DiagnosticScope)
    (check : Beam.Broker.ServerRuntime → Beam.Broker.Response → Array Beam.Broker.SyncFileProgress →
      Array Beam.Broker.StreamDiagnostic → IO Unit) :
    IO Unit :=
  WorkerFixture.withWorkerRuntime stem copySaveProjectFixture fun root server => do
    writeSaveWarningFile root "-- warning-only save"
    let (response, progress, diagnostics) ← WorkerFixture.callWithStream server {
      payload := .saveOlean { path := "SaveSmoke/B.lean", diagnosticScope? := scope? }
    }
    check server response progress diagnostics

/-- A save returns the sync verdict it established, and its sync streams under the requested
scope. Which diagnostics each scope streams is the sync contract (`broker.lean.warning-only-sync`);
this checks that save routes its scope there. -/
@[beam_case inprocess "broker.save-verdict.warning-only-save" needs "lean-worker"
    bug "T1-5 N2" "the all scope streams the warning once" in windows]
def warningOnlySave : IO Unit := do
  for (label, scope?) in [("default", none), ("all", some Beam.Broker.DiagnosticScope.all)] do
    saveWarningOnly s!"save-warning-{label}" scope? fun _ response progress diagnostics => do
      let payload ← requireResponseResult "response" response
      expectNoReplayDiagnosticsField s!"{label} save" payload
      let verdict ← expectSyncVerdict s!"{label} save" payload 1 true
      require s!"{label} save: the verdict counts the one warning exactly"
        (verdict.diagnostics.counts == { warning := 1 } && verdict.readiness.blockingErrorCount == 0)
      require s!"{label} save: file progress completes"
        ((← requireFileProgress s!"{label} save" response).done && progress.back?.map (·.done) == some true)
      match scope? with
      | none => require s!"{label} save: the default scope streams no warning" diagnostics.isEmpty
      | some _ =>
          require s!"{label} save: the all scope streams the warning once: {diagnostics.map (·.path)}"
            (diagnostics.size == 1 && diagnostics.all fun item =>
              item.path == "SaveSmoke/B.lean" && item.severity? == some .warning)

/-- Saving an unchanged document again returns its verdict without replaying its diagnostics. -/
@[beam_case inprocess "broker.save-verdict.unchanged-resave" needs "lean-worker"]
def unchangedResave : IO Unit :=
  saveWarningOnly "save-unchanged-resave" (some .all) fun server first _ _ => do
    discard <| requireResponseResult "first" first
    let (response, progress, diagnostics) ← WorkerFixture.callWithStream server {
      payload := .saveOlean { path := "SaveSmoke/B.lean", diagnosticScope? := some .all }
    }
    let payload ← requireResponseResult "response" response
    expectNoReplayDiagnosticsField "unchanged save" payload
    discard <| expectSyncVerdict "unchanged save" payload 1 true
    require "unchanged save: file progress completes"
      ((← requireFileProgress "unchanged save" response).done && progress.all (·.done))
    require s!"unchanged save replays no diagnostics, got {(toJson diagnostics).compress}" diagnostics.isEmpty

/-- A document with errors is refused with its sync verdict and save-blocking evidence. The code is
the generic `invalidParams` (D4 F5), so the refusal is recognized by its message prefix. -/
@[beam_case inprocess "broker.save-verdict.document-error-refusal" needs "lean-worker"
    bug "T1-5 N2" "the stream includes the error" in windows]
def documentErrorRefusal : IO Unit :=
  WorkerFixture.withWorkerRuntime "save-document-error" copySaveProjectFixture fun root server => do
    IO.FS.writeFile (root / "SaveSmoke" / "B.lean")
      "def bVal : Nat := 1\n\ndef brokenSave : Nat := \"oops\"\n"
    let (response, _, diagnostics) ← WorkerFixture.callWithStream server {
      payload := .saveOlean { path := "SaveSmoke/B.lean", diagnosticScope? := some .all }
    }
    discard <| requireErrorCode "response" "invalidParams" response
    let some error := response.error?
      | throw <| IO.userError s!"expected a save error payload, got {(toJson response).compress}"
    require s!"the refusal explains itself and lists command messages, got {error.message}"
      (error.message.startsWith "cannot save artifacts for a document with errors; " &&
        error.message.contains "commandMessages:")
    let verdict ← expectErrorSyncVerdict "document-error save" error false
    let readiness := verdict.readiness
    require s!"the verdict carries save-blocking evidence, got {(toJson verdict).compress}"
      (readiness.blockingErrorCount != 0 &&
        !(readiness.blockingDiagnostics.isEmpty && readiness.blockingMessages.isEmpty) &&
        readiness.blockingDiagnostics.all (·.saveBlocking) && readiness.blockingMessages.all (·.saveBlocking))
    require s!"the stream includes the error, got {(toJson diagnostics).compress}"
      (diagnostics.any fun item => item.path == "SaveSmoke/B.lean" && item.severity? == some .error)

/-- Close-save returns its save's sync verdict and closes the document. Kept as it was until
close-save is decided (D4 F24). -/
@[beam_case inprocess "broker.save-verdict.close-save-verdict" needs "lean-worker"
    bug "T1-5 N2" "expected full close-save non-error diagnostics for SaveSmoke/B.lean" in windows]
def closeSaveVerdict : IO Unit :=
  WorkerFixture.withWorkerRuntime "save-close-verdict" copySaveProjectFixture fun root server => do
    writeSaveWarningFile root "-- full close-save"
    let (closeResp, closeProgress, closeDiagnostics) ← WorkerFixture.callWithStream server {
      payload := .close {
        path := "SaveSmoke/B.lean"
        saveArtifacts? := some true
        diagnosticScope? := some .all
      }
    }
    let closePayload ← requireResponseResult "closeResp" closeResp
    expectNoReplayDiagnosticsField "full close-save" closePayload
    let closeClosed ← IO.ofExcept <| closePayload.getObjValAs? Bool "closed"
    if !closeClosed then
      throw <| IO.userError s!"expected close-save payload to report closed = true, got {closePayload.compress}"
    let savedPayload ← IO.ofExcept <| closePayload.getObjVal? "saved"
    let closeVersion ← IO.ofExcept <| savedPayload.getObjValAs? Nat "version"
    if closeVersion != 1 then
      throw <| IO.userError s!"expected close-save saved version 1, got {closeVersion}"
    let closeSyncVerdict ← expectSyncVerdict "full close-save" savedPayload closeVersion true
    if closeSyncVerdict.readiness.blockingErrorCount != 0 ||
        closeSyncVerdict.diagnostics.counts.warning == 0 then
      throw <| IO.userError
        s!"expected full close-save sync verdict to preserve warning-only verdict, got {(toJson closeSyncVerdict).compress}"
    let closeTop := ← requireFileProgress "full close-save" closeResp
    if !closeTop.done then
      throw <| IO.userError s!"expected full close-save top-level fileProgress.done = true, got {(toJson closeTop).compress}"
    let some closeLast := closeProgress.back?
      | throw <| IO.userError "expected full close-save to stream fileProgress events"
    if !closeLast.done then
      throw <| IO.userError
        s!"expected full close-save streamed progress to finish, got {(toJson closeLast).compress}"
    if closeDiagnostics.isEmpty then
      throw <| IO.userError "expected full close-save to stream diagnostics"
    expectNonErrorDiagnosticsForPath "full close-save" "SaveSmoke/B.lean" closeDiagnostics
    expectWarningDiagnosticPresent "full close-save" closeDiagnostics

    let openDocsPayload ← requireResponseResult "openDocs" <| ← WorkerFixture.callRequest server {
      Beam.Broker.Request.openDocs with
      workspaceId? := some testWorkspaceId
    }
    expectNoTrackedLeanDoc openDocsPayload "SaveSmoke/B.lean"

end BeamTest.Broker.SaveStreamTest
