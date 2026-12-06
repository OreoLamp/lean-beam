/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.Errors
import Beam.Broker.Lean
import Beam.Broker.Server
import BeamTest.Broker.FixtureUtil
import BeamTest.Broker.JsonAssert
import Beam.Cli.LeanOperation
import BeamTest.Broker.DocumentFixture
import BeamTest.Broker.FixtureChild

/-! Own source admission and refresh behavior across file observations and document scopes. -/
namespace BeamTest.Broker.DocumentAdmissionTest

open Lean
open Lean.Lsp
open Beam.Broker
open BeamTest.Broker.JsonAssert
open BeamTest.Broker.TestUtil (withFixtureCleanup withScratchDir)
open BeamTest.Broker.DocumentFixture (heldSourceRead)
open BeamTest.Broker.FixtureChild

private def documentAdmissionRequests (workspaceId path : String) : Array Request :=
  let handle : Handle := {
    workspaceId, epoch := 1, session := "session", raw := Json.mkObj [("value", toJson "raw")]
  }
  let requests : Array Request := #[
    Beam.Cli.leanUpdateRequest path,
    Beam.Cli.leanSyncRequest path .errors,
    Beam.Cli.leanRefreshRequest path .errors,
    Beam.Cli.leanRunAtRequest path 1 0 0 "#check Nat",
    Beam.Cli.leanHoverRequest path 1 0 0,
    Beam.Cli.leanDocumentSymbolsRequest path 1,
    { payload := .codeActionResolve { path, version? := some 1, codeAction := { title := "fixture" } } },
    { payload := .goals { path, version? := some 1, line := 0, character := 0 } },
    Beam.Cli.leanRunWithRequest path handle "skip",
    Beam.Cli.leanReleaseRequest path handle,
    Beam.Cli.leanSaveRequest path .errors,
    Beam.Cli.leanCloseSaveRequest path .errors
  ]
  requests.map fun request => { request with workspaceId? := some workspaceId }

private def requireDocumentBoundaryFailure
    (root path : System.FilePath) (response : Response) : IO Unit := do
  discard <| requireError "document admission" "invalidParams"
    s!"document '{path}' resolves outside workspace root '{root}'; select a workspace containing the document"
    response

private def admissionSymlink (target link : System.FilePath) : IO Unit := do
  let result ← IO.Process.output { cmd := "ln", args := #["-s", target.toString, link.toString] }
  require "document admission fixture creates its owned symlink" (result.exitCode == 0)

private def heldSourceWriter
    (fifo writerReady releaseWriter : System.FilePath) : IO.Process.SpawnArgs := {
  cmd := "python3"
  args := #["-c",
    "import pathlib, sys, time\nwith open(sys.argv[1], 'w') as stream:\n pathlib.Path(sys.argv[2]).write_text('ready')\n while not pathlib.Path(sys.argv[3]).exists(): time.sleep(0.01)\n stream.write('def admittedFixture : Nat := 1\\n')",
    fifo.toString, writerReady.toString, releaseWriter.toString]
}

/-- A controlled LSP channel records document operations and answers the real sync barrier. -/
private def withDocumentAdmissionSession
    (root : System.FilePath)
    (act : ServerRuntime → IO.Ref (Array (String × Json)) → IO Unit)
    (replyBarrier : PendingRequest → Json → IO Unit := PendingRequest.resolveResponse)
    (readSource : System.FilePath → IO ByteArray := IO.FS.readBinFile) : IO Unit := do
  let workspaceId := "document-admission"
  let runtime ← ServerRuntime.create { root } workspaceId (readSource := readSource)
  withFixtureCleanup (cleanup := runtime.close) do
    withShutdownObservedSession workspaceId root (root / "shutdown") .exit fun initial => do
      let writes ← IO.mkRef (#[] : Array (String × Json))
      let opened ← IO.mkRef (none : Option TextDocumentItem)
      let session := { initial with stdin := { initial.stdin with putStr := fun text => do
        let [_, body] := text.splitOn "\r\n\r\n"
          | throw <| IO.userError "document admission fixture expected one complete LSP frame"
        let message ← IO.ofExcept <| Json.parse body
        let method ← IO.ofExcept <| message.getObjValAs? String "method"
        writes.modify (·.push (method, message))
        if method == "textDocument/didOpen" then
          let params ← IO.ofExcept <| message.getObjVal? "params"
          let params : DidOpenTextDocumentParams ← IO.ofExcept <| fromJson? params
          opened.set (some params.textDocument)
        else if method == "textDocument/didChange" then
          let params ← IO.ofExcept <| message.getObjVal? "params"
          let document ← IO.ofExcept <| params.getObjVal? "textDocument"
          let changes ← IO.ofExcept <| params.getObjValAs? (Array Json) "contentChanges"
          let [change] := changes.toList
            | throw <| IO.userError "document admission fixture expected one full change"
          opened.set <| some {
            uri := ← IO.ofExcept <| document.getObjValAs? String "uri"
            languageId := "lean"
            version := ← IO.ofExcept <| document.getObjValAs? Nat "version"
            text := ← IO.ofExcept <| change.getObjValAs? String "text"
          }
        else if method == diagnosticsBarrierMethod || method == "shutdown" then
          let id ← IO.ofExcept <| message.getObjValAs? Lean.JsonRpc.RequestID "id"
          let some pending ← PendingRequestStore.remove initial.pending id
            | throw <| IO.userError "document admission fixture request was not registered"
          if method == "shutdown" then
            PendingRequest.resolveResponse pending Json.null
          else
            let some document ← opened.get
              | throw <| IO.userError "document admission barrier preceded didOpen"
            let barrier : DiagnosticsBarrierResult := {
              version := document.version
              hasFatalSnapshot := false
              saveReadiness := {
                version := document.version
                textHash := hash document.text.crlfToLf
              }
            }
            replyBarrier pending (toJson barrier)
        else if method == "exit" then
          initial.stdin.putStr "\n"
      } }
      runtime.state.atomically do
        let state ← get
        let some workspace := state.workspaces.get? workspaceId
          | throw <| IO.userError "document admission fixture workspace is missing"
        let workspace := { workspace with lean := { nextEpoch := 2, session? := some session } }
        set { state with workspaces := state.workspaces.insert workspaceId workspace }
      withFixtureCleanup (act runtime writes) runtime.close

private def requireSourceInputFailure (label : String) (response : Response) : IO Unit := do
  let some error := response.error?
    | throw <| IO.userError s!"{label}: expected a document input failure"
  require s!"{label}: expected invalidParams, got {error.code}: {error.message}"
    (error.code == "invalidParams")

private def requireReleasedDocumentScopes (label : String) (runtime : ServerRuntime) : IO Unit :=
  runtime.state.atomically do
    for (_, workspace) in (← get).workspaces.toList do
      require s!"{label}: document scopes are released" workspace.documents.entries.isEmpty

private def checkDocumentSourceInputs : IO Unit := withScratchDir fun root => do
  let main := root / "Main.lean"
  let reads ← IO.mkRef (0 : Nat)
  let readSource := fun (path : System.FilePath) => do
    reads.modify (· + 1)
    -- Record a forbidden call before an assertion that the handler may catch; never block on FIFO.
    require "a content reader receives only regular sources" ((← path.metadata).type == .file)
    IO.FS.readBinFile path
  let cold ← ServerRuntime.create { root } "document-admission" (readSource := readSource)
  withFixtureCleanup (cleanup := cold.close) do
    IO.FS.writeFile main "def sourceInputFixture : Nat := 1\n"
    IO.FS.writeFile (root / "notes.txt") "ordinary notes\n"
    IO.FS.writeFile (root / "UPPER.LEAN") "def uppercaseFixture := 1\n"
    IO.FS.createDirAll (root / "Directory.lean")
    admissionSymlink main (root / "Alias.txt")
    admissionSymlink (root / "notes.txt") (root / "Notes.lean")
    admissionSymlink (root / "Missing.lean") (root / "Dangling.lean")
    admissionSymlink (root / "Loop.lean") (root / "Loop.lean")
    let fifo := root / "Stream.lean"
    let made ← IO.Process.output { cmd := "mkfifo", args := #[fifo.toString] }
    require "source-kind fixture creates a nonregular input" (made.exitCode == 0)
    let rejected := #["Missing.lean", "Absent/Child.lean", "Absent/../Main.lean", "Main.lean/x", "",
      "Directory.lean", "notes.txt", "UPPER.LEAN", "Notes.lean", "Dangling.lean",
      "Loop.lean", "Loop.lean/Child.lean", "Stream.lean"]
    for path in rejected do
      for request in documentAdmissionRequests "document-admission" path do
        let response ← cold.dispatchRequest request
        requireSourceInputFailure s!"cold source {path}" response
        if #["Missing.lean", "Absent/Child.lean", "Absent/../Main.lean", "Dangling.lean"].contains path then
          require "missing sources are reported directly"
            (response.error?.any (·.message.contains "does not exist"))
        if #["Loop.lean", "Loop.lean/Child.lean"].contains path then
          require "unresolvable sources are not reported as missing"
            (response.error?.any (·.message.contains "cannot be resolved"))
        requireReleasedDocumentScopes "rejected cold source" cold
    let denied := root / "Denied"
    let deniedSource := denied / "Main.lean"
    IO.FS.createDir denied
    IO.FS.writeFile deniedSource "def deniedSourceFixture := 1\n"
    let restricted ← IO.Process.output { cmd := "chmod", args := #["000", denied.toString] }
    require "restrict source ancestor permissions" (restricted.exitCode == 0)
    let restorePermissions := do
      let restored ← IO.Process.output { cmd := "chmod", args := #["700", denied.toString] }
      require "restore source ancestor permissions" (restored.exitCode == 0)
    withFixtureCleanup (cleanup := restorePermissions) do
      match ← deniedSource.metadata.toBaseIO with
      | .error (.permissionDenied ..) =>
          let response ← cold.dispatchRequest {
            workspaceId? := some "document-admission"
            payload := .updateFile { path := deniedSource.toString }
          }
          require "source resolution preserves a genuine permission failure"
            (response.error?.any (·.code == "internalError"))
          requireReleasedDocumentScopes "inaccessible source" cold
          IO.println "source permission fixture: inaccessible ancestor retains internalError"
      | .ok _ =>
          let some binDir := (← IO.appPath).parent
            | throw <| IO.userError "cannot locate the broker protocol test executable directory"
          let reporter := binDir / ".." / ".." / ".." / "tests" / "beam_test" / "host_skips.py"
          let skip ← IO.Process.output {
            cmd := "python3"
            args := #["-E", "-S", reporter.toString, "broker-source-permission",
              "run as a POSIX user whose process cannot traverse a mode-000 directory"]
          }
          if skip.exitCode != 0 then
            throw <| IO.userError skip.stderr.trimAscii.toString
          IO.eprint skip.stderr
      | .error error => throw error
    require "rejected source inputs never invoke the content reader" ((← reads.get) == 0)
    cold.state.atomically do
      let some workspace := (← get).workspaces.get? "document-admission"
        | throw <| IO.userError "source-input workspace is missing"
      require "rejected source inputs never allocate a backend"
        (workspace.lean.session?.isNone && workspace.metrics.sessionStarts == 0)
    withDocumentAdmissionSession root (readSource := readSource) fun runtime writes => do
      for path in #["Main.lean", "Alias.txt"] do
        require "aliases follow the canonical Lean target" (← runtime.dispatchRequest {
          workspaceId? := some "document-admission", payload := .updateFile { path }
        }).ok
      require "aliases of one Lean target share didOpen"
        ((← writes.get).map Prod.fst == #["textDocument/didOpen", importBasisCaptureMethod])
      for (path, text) in #[("Empty.lean", ""), ("Space λ.lean", "-- λ\r\ndef crlfFixture := 1\r\n"),
          ("Malformed.lean", "this is not valid Lean\n")] do
        IO.FS.writeFile (root / path) text
        require "source admission does not filter source contents" (← runtime.dispatchRequest {
          workspaceId? := some "document-admission", payload := .updateFile { path }
        }).ok
      let before ← writes.get
      let readCount ← reads.get
      for path in rejected do
        for request in documentAdmissionRequests "document-admission" path do
          requireSourceInputFailure s!"warm source {path}" (← runtime.dispatchRequest request)
      require "rejected warm inputs do not read source" ((← reads.get) == readCount)
      require "rejected warm inputs do not write document operations" ((← writes.get) == before)
      requireReleasedDocumentScopes "rejected warm source" runtime
      -- A formerly admitted source can cease to be a regular file; cleanup still owns its URI.
      IO.FS.removeFile main
      IO.FS.createDir main
      requireSourceInputFailure "refresh of a replaced source" (← runtime.dispatchRequest {
        workspaceId? := some "document-admission", payload := .refreshFile { path := "Main.lean" }
      })
      require "failed refresh preserves the tracked document" ((← writes.get) == before)
      for (path, closed) in #[("Never.lean", false), ("notes.txt", false),
          ("Main.lean", true), ("Main.lean", false)] do
        let result ← requireResponseResult "plain close removal" (← runtime.dispatchRequest {
          workspaceId? := some "document-admission", payload := .close { path }
        })
        requireJsonBool "plain close removal" "closed" closed result
      require "plain close sends exactly one didClose"
        (((← writes.get).filter (fun write => write.1 == "textDocument/didClose")).size == 1)
      require "cleanup never reads contents" ((← reads.get) == readCount)
      requireSourceInputFailure "an unresolvable cleanup path" (← runtime.dispatchRequest {
        workspaceId? := some "document-admission"
        payload := .close { path := "Absent/../Main.lean" }
      })
      requireReleasedDocumentScopes "plain close" runtime

private def checkSourceEncoding : IO Unit := withScratchDir fun root => do
  let path := root / "Encoding.lean"
  let source := "-- valid λ\r\ndef encodingFixture := 1\r\n"
  let invalid := ByteArray.mk #[0xff]
  let requireEncodingFailure := fun label response => do
    requireSourceInputFailure label response
    require s!"{label}: identifies invalid encoding"
      (response.error?.any (·.message.contains "not valid UTF-8"))
  let cold ← ServerRuntime.create { root } "document-admission"
  withFixtureCleanup (cleanup := cold.close) do
    IO.FS.writeBinFile path invalid
    for request in documentAdmissionRequests "document-admission" path.toString do
      requireEncodingFailure "cold source encoding" (← cold.dispatchRequest request)
    requireReleasedDocumentScopes "cold source encoding" cold
    cold.state.atomically do
      let some workspace := (← get).workspaces.get? "document-admission"
        | throw <| IO.userError "source-encoding workspace is missing"
      require "invalid source encoding never allocates a backend"
        (workspace.lean.session?.isNone && workspace.metrics.sessionStarts == 0)
    withDocumentAdmissionSession root fun runtime writes => do
      IO.FS.writeFile path source
      let before ← requireResponseResult "valid UTF-8 source" (← runtime.dispatchRequest {
        workspaceId? := some "document-admission", payload := .updateFile { path := path.toString }
      })
      let version ← IO.ofExcept <| before.getObjValAs? Nat "version"
      let sent ← writes.get
      IO.FS.writeBinFile path invalid
      for request in documentAdmissionRequests "document-admission" path.toString do
        requireEncodingFailure "warm source encoding" (← runtime.dispatchRequest request)
      require "invalid source encoding preserves the tracked document" ((← writes.get) == sent)
      requireReleasedDocumentScopes "warm source encoding" runtime
      IO.FS.writeFile path source
      let repaired ← requireResponseResult "repaired UTF-8 source" (← runtime.dispatchRequest {
        workspaceId? := some "document-admission", payload := .updateFile { path := path.toString }
      })
      require "repair preserves the last accepted source version"
        ((← IO.ofExcept <| repaired.getObjValAs? Nat "version") == version)
      requireJsonBool "repair preserves the last accepted source contents" "changed" false repaired
      IO.FS.writeBinFile path invalid
      for closed in #[true, false] do
        let result ← requireResponseResult "close an invalid UTF-8 source" (← runtime.dispatchRequest {
          workspaceId? := some "document-admission", payload := .close { path := path.toString }
        })
        requireJsonBool "close an invalid UTF-8 source" "closed" closed result
      require "invalid source cleanup sends exactly one didClose"
        ((← writes.get).map Prod.fst == (sent.map Prod.fst).push "textDocument/didClose")
      requireReleasedDocumentScopes "invalid source cleanup" runtime

private def checkSourceObservationFailures : IO Unit := withScratchDir fun root => do
  let path := root / "Fault.lean"
  let errors : Array (String × Option IO.Error) := #[
    ("deleted during read", none),
    ("permission", some <| .permissionDenied (some path.toString) 0 "fixture permission failure"),
    ("resource", some <| .resourceExhausted (some path.toString) 0 "fixture resource failure"),
    ("hardware", some <| .hardwareFault 0 "fixture hardware failure"),
    ("invalid read argument", some <| .invalidArgument (some path.toString) 0 "fixture read failure"),
    ("unexpected reader fault", some <| .userError "fixture unexpected reader fault")
  ]
  for (label, error?) in errors do
    IO.FS.writeFile path "def observationFixture := 1\n"
    let reads ← IO.mkRef (0 : Nat)
    let readSource := fun selected => do
      reads.modify (· + 1)
      let bytes ← IO.FS.readBinFile selected
      if let some error := error? then throw error
      -- Exercise the actual mtime race, after strict admission and a successful content read.
      IO.FS.removeFile selected
      pure bytes
    withDocumentAdmissionSession root (readSource := readSource) fun runtime writes => do
      let response ← runtime.dispatchRequest {
        workspaceId? := some "document-admission", payload := .updateFile { path := path.toString }
      }
      let some error := response.error?
        | throw <| IO.userError s!"{label}: expected an observation failure"
      require s!"{label}: preserves the observation failure category"
        (error.code == if error?.isNone then "invalidParams" else "internalError")
      require s!"{label}: exercises a real content read" ((← reads.get) == 1)
      require s!"{label}: failure precedes backend document writes" (← writes.get).isEmpty
      requireReleasedDocumentScopes label runtime

private def checkDocumentAdmission : IO Unit := withScratchDir fun base => do
  let selectedRoot := base / "workspace"
  let external := base / "external"
  let sibling := base / "workspace-other"
  IO.FS.createDirAll (selectedRoot / "sub")
  IO.FS.createDirAll (external / "nested")
  IO.FS.createDirAll sibling
  let root ← Beam.resolveExistingPath selectedRoot
  let inside := root / "Main.lean"
  let outside := external / "Other.lean"
  let source := "def admissionFixture : Nat := 1\n"
  for path in #[inside, outside, external / "nested" / "Other.lean", sibling / "Other.lean"] do
    IO.FS.writeFile path source
  admissionSymlink inside (root / "inside-alias.lean")
  admissionSymlink outside (root / "outside-alias.lean")
  admissionSymlink (external / "nested") (root / "outside-directory")
  admissionSymlink (root / "sub") (base / "root-alias")
  admissionSymlink root (base / "workspace-alias")
  let cold ← ServerRuntime.create { root } "document-admission"
  withFixtureCleanup (cleanup := cold.close) do
    for path in #[outside.toString, (sibling / "Other.lean").toString,
        "../external/Other.lean", "outside-alias.lean", "outside-directory/Other.lean",
        "outside-directory/../Other.lean",
        (base / "root-alias" / ".." / ".." / "external" / "Other.lean").toString] do
      let canonical ← Beam.resolvePathAgainstRoot root (System.FilePath.mk path)
      for request in documentAdmissionRequests "document-admission" path do
        requireDocumentBoundaryFailure root canonical (← cold.dispatchRequest request)
    require "plain close permits cleanup without opening an external document"
      (← cold.dispatchRequest {
        workspaceId? := some "document-admission"
        payload := .close { path := outside.toString }
      }).ok
    let stats ← requireResponseResult "rejected document stats" <|
      ← cold.dispatchRequest { Request.stats with workspaceId? := some "document-admission" }
    let session ← requireObjVal "rejected document stats" "session" stats
    requireJsonBool "rejected document session" "active" false session
    let metrics ← requireObjVal "rejected document stats" "metrics" stats
    require "rejected documents start no session"
      ((← IO.ofExcept <| metrics.getObjValAs? Nat "sessionStarts") == 0)
  withDocumentAdmissionSession root fun runtime writes => do
    for path in #["Main.lean", inside.toString, "sub/../Main.lean", "inside-alias.lean",
        (base / "root-alias" / ".." / "Main.lean").toString] do
      let response ← runtime.dispatchRequest {
        workspaceId? := some "document-admission", payload := .updateFile { path }
      }
      require "in-root aliases are admitted" response.ok
    require "in-root aliases share one didOpen"
      ((← writes.get).map Prod.fst == #["textDocument/didOpen", importBasisCaptureMethod])
    for request in documentAdmissionRequests "document-admission" outside.toString do
      requireDocumentBoundaryFailure root (← Beam.resolveExistingPath outside)
        (← runtime.dispatchRequest request)
    require "plain close remains harmless for an untracked external path"
      (← runtime.dispatchRequest {
        workspaceId? := some "document-admission"
        payload := .close { path := outside.toString }
      }).ok
    require "rejected document requests do not write to an existing session"
      ((← writes.get).map Prod.fst == #["textDocument/didOpen", importBasisCaptureMethod])
    let dependencyRoot := root / ".lake" / "packages" / "dependency"
    let dependency := dependencyRoot / "Dep.lean"
    IO.FS.createDirAll dependencyRoot
    IO.FS.writeFile dependency source
    let response ← runtime.dispatchRequest {
      workspaceId? := some "document-admission"
      payload := .updateFile { path := dependency.toString }
    }
    require "dependency sources physically within the root are admitted" response.ok
    let gone := root / "Gone.lean"
    IO.FS.writeFile gone source
    require "deleted-source fixture opens its document" (← runtime.dispatchRequest {
      workspaceId? := some "document-admission", payload := .syncFile { path := gone.toString }
    }).ok
    let before ← writes.get
    -- This owned fixture simulates an editor deleting a tracked source file.
    IO.FS.removeFile gone
    let failedRefresh ← runtime.dispatchRequest {
      workspaceId? := some "document-admission", payload := .refreshFile { path := gone.toString }
    }
    require "refresh reports a structured failure for missing source" failedRefresh.error?.isSome
    require "failed refresh leaves the tracked document open" ((← writes.get) == before)
    for _ in [:2] do
      require "plain close remains available after source deletion" (← runtime.dispatchRequest {
        workspaceId? := some "document-admission", payload := .close { path := gone.toString }
      }).ok
    require "repeated missing-source close sends exactly one didClose"
      ((← writes.get).map Prod.fst == (before.map Prod.fst).push "textDocument/didClose")
    runtime.state.atomically do
      let some workspace := (← get).workspaces.get? "document-admission"
        | throw <| IO.userError "deleted-source fixture workspace is missing"
      let some session := workspace.lean.session?
        | throw <| IO.userError "deleted-source fixture session is missing"
      require "missing-source close removes the tracked document"
        (!(session.docs.contains (sessionUri gone)))
      require "missing-source cleanup releases every admission" workspace.documents.entries.isEmpty
  withDocumentAdmissionSession (base / "workspace-alias") fun runtime writes => do
    let response ← runtime.dispatchRequest {
      workspaceId? := some "document-admission", payload := .updateFile { path := "Main.lean" }
    }
    require "a symlinked workspace root admits its canonical document" response.ok
    require "a symlinked workspace root opens exactly one document"
      ((← writes.get).map Prod.fst == #["textDocument/didOpen", importBasisCaptureMethod])

/-- Rejection must finish while an attempted source read would be blocked by the owned writer. -/
private def checkDocumentAdmissionBeforeRead : IO Unit := withScratchDir fun base => do
  IO.FS.createDirAll (base / "workspace")
  let root ← Beam.resolveExistingPath (base / "workspace")
  let fifo := base / "Outside.lean"
  let writerReady := base / "writer-ready"
  let releaseWriter := base / "release-writer"
  let runtime ← ServerRuntime.create { root } "document-admission"
  withFixtureCleanup (cleanup := runtime.close) do
    let result ← IO.Process.output { cmd := "mkfifo", args := #[fifo.toString] }
    require "document admission fixture creates its owned FIFO" (result.exitCode == 0)
    withFixtureChild (heldSourceWriter fifo writerReady releaseWriter) fun _ writer => do
      let task ← IO.asTask (prio := Task.Priority.dedicated) <| runtime.dispatchRequest {
        workspaceId? := some "document-admission"
        payload := .updateFile { path := fifo.toString }
      }
      try
        let some (.ok response) ← Beam.waitTaskWithTimeout task 5000
          | throw <| IO.userError "external document rejection waited for source contents"
        requireDocumentBoundaryFailure root (← Beam.resolveExistingPath fifo) response
        require "external document rejection did not open its source stream"
          (!(← writerReady.pathExists))
      finally
        IO.FS.writeFile releaseWriter "release"
        cleanupFixtureChild writer
        let some _ ← Beam.waitTaskWithTimeout task 5000
          | throw <| IO.userError "document admission fixture left a source read running"

private inductive RefreshRace where
  | retargetAlias
  | newerUpdate
  | pendingSync
  deriving BEq

/-- Refresh keeps its admitted identity and preserves newer accepted reads and their live permits. -/
private def checkRefreshAdmittedIdentity (race : RefreshRace := .retargetAlias) : IO Unit := withScratchDir fun base => do
  IO.FS.createDirAll (base / "workspace")
  let root ← Beam.resolveExistingPath (base / "workspace")
  let path := root / "Refresh.lean"
  let alias := root / "alias.lean"
  let outside := base / "Outside.lean"
  let newerRead := race != .retargetAlias
  let heldBarrier ← Std.Mutex.new
    (race == .pendingSync, (none : Option (PendingRequest × Json)))
  let barrierEntered ← IO.Promise.new
  let releaseBarrier : IO Unit := do
    let held? ← heldBarrier.atomically do
      let (_, pending?) ← get
      set (false, (none : Option (PendingRequest × Json)))
      pure pending?
    if let some (pending, result) := held? then pending.resolveResponse result
  let newerTask? ← IO.mkRef (none : Option (Task (Except IO.Error Response)))
  IO.FS.writeFile path "def admittedFixture : Nat := 1\n"
  let (readSource, readEntered, releaseRead) ← heldSourceRead path
  admissionSymlink path alias
  IO.FS.writeFile outside "def outsideFixture := 2\n"
  withDocumentAdmissionSession root (readSource := readSource) (replyBarrier := fun pending result => do
    let hold ← heldBarrier.atomically do
      let (armed, _) ← get
      if armed then set (false, some (pending, result))
      pure armed
    if hold then
      barrierEntered.resolve ()
    else
      pending.resolveResponse result) fun runtime writes => do
    let newerDoc ← IO.mkRef (none : Option DocState)
    let newerPermit? ← IO.mkRef (none : Option DocumentAdmission.Permit)
    let uri := sessionUri (← Beam.resolveExistingPath path)
    let prior ← BeamTest.Broker.DocumentFixture.accepted <|
      DocumentState.FileSnapshot.ofText "def prior := 0\n" default
    runtime.state.atomically do
      let state ← get
      let some workspace := state.workspaces.get? "document-admission"
        | throw <| IO.userError "refresh fixture workspace is missing"
      let some session := workspace.lean.session?
        | throw <| IO.userError "refresh fixture session is missing"
      let session := { session with docs := session.docs.insert uri prior }
      let workspace := { workspace with
        nextFileSnapshotSeq := prior.syncSnapshotSeq + 1
        lean := { workspace.lean with session? := some session } }
      set { state with workspaces := state.workspaces.insert "document-admission" workspace }
    let task ← IO.asTask (prio := Task.Priority.dedicated) <| runtime.dispatchRequest {
      workspaceId? := some "document-admission"
      payload := .refreshFile { path := alias.toString }
    }
    try
      let some (some ()) ← Beam.waitTaskWithTimeout readEntered 5000
        | throw <| IO.userError "refresh fixture did not capture its admitted read"
      require "refresh does not close before its source read completes" (← writes.get).isEmpty
      if newerRead then
        -- The old read retains its captured bytes; newer reads see the changed regular file.
        IO.FS.writeFile path "def newestFixture : Nat := 2\n"
        if race == .pendingSync then
          let newer ← IO.asTask (prio := .dedicated) <| runtime.dispatchRequest {
            workspaceId? := some "document-admission"
            payload := .syncFile { path := path.toString }
          }
          newerTask?.set (some newer)
          let some (some ()) ← Beam.waitTaskWithTimeout barrierEntered.result? 5000
            | throw <| IO.userError "newer sync did not reach its diagnostics barrier"
          newerPermit?.set <| some <| ← runtime.state.atomically do
            let some workspace := (← get).workspaces.get? "document-admission"
              | throw <| IO.userError "pending-sync fixture workspace is missing"
            let some (permit, phase) := workspace.documents.entries.head?
              | throw <| IO.userError "pending sync has no admission permit"
            require "newer sync retains a live permit" (phase == .reading && permit.uri == uri)
            pure permit
        else
          let updated ← runtime.dispatchRequest {
            workspaceId? := some "document-admission"
            payload := .updateFile { path := path.toString }
          }
          require "a newer source read completes while refresh is held" updated.ok
        newerDoc.set <| ← runtime.state.atomically do
          let state ← get
          pure <| state.workspaces.get? "document-admission"
            |>.bind (·.lean.session?) |>.bind (·.docs.get? uri)
      else
        IO.FS.removeFile alias
        admissionSymlink outside alias
      releaseRead
      let some (.ok response) ← Beam.waitTaskWithTimeout task 5000
        | throw <| IO.userError "refresh did not complete its admitted snapshot"
      require "refresh of the admitted source succeeds" response.ok
      let sent ← writes.get
      let expected :=
        if race == .pendingSync then
          #["textDocument/didChange", "textDocument/didSave", importBasisCaptureMethod,
            diagnosticsBarrierMethod, diagnosticsBarrierMethod]
        else if newerRead then
          #["textDocument/didChange", "textDocument/didSave", importBasisCaptureMethod,
            diagnosticsBarrierMethod]
        else
          #["textDocument/didClose", "textDocument/didOpen", importBasisCaptureMethod,
            diagnosticsBarrierMethod]
      require "refresh only closes its current admitted source read" (sent.map Prod.fst == expected)
      if newerRead then
        let some newer ← newerDoc.get
          | throw <| IO.userError "refresh fixture lost its newer document"
        let current ← runtime.state.atomically do
          let state ← get
          pure <| state.workspaces.get? "document-admission"
            |>.bind (·.lean.session?) |>.bind (·.docs.get? uri)
        let some current := current
          | throw <| IO.userError "old refresh erased the newer document"
        require "old refresh preserves the newer read, source and accepted basis"
          (DocumentState.basis current == DocumentState.basis newer &&
            current.rawSourceHash == newer.rawSourceHash &&
            current.syncSnapshotSeq == newer.syncSnapshotSeq)
      if let some permit ← newerPermit?.get then
        runtime.state.atomically do
          let some workspace := (← get).workspaces.get? "document-admission"
            | throw <| IO.userError "pending-sync fixture workspace is missing"
          require "stale refresh does not revoke the newer pending sync"
            ((workspace.documents.check permit).isOk)
        let some newer ← newerTask?.get
          | throw <| IO.userError "pending-sync fixture lost its task"
        require "newer sync still awaits its controlled barrier" (!(← IO.hasFinished newer))
        releaseBarrier
        let some (.ok response) ← Beam.waitTaskWithTimeout newer 5000
          | throw <| IO.userError "newer sync did not complete after its barrier"
        require "newer sync succeeds after stale refresh" response.ok
        runtime.state.atomically do
          let some workspace := (← get).workspaces.get? "document-admission"
            | throw <| IO.userError "pending-sync fixture workspace is missing"
          require "refresh and newer sync release their own permits"
            workspace.documents.entries.isEmpty
      for (method, message) in sent do
        let params ← IO.ofExcept <| message.getObjVal? "params"
        if method == diagnosticsBarrierMethod then
          require "refresh barrier retains the admitted canonical URI"
            (params == toJson (WaitForDiagnosticsParams.mk uri (if newerRead then 2 else 1)))
        else
          let document ← IO.ofExcept <| params.getObjVal? "textDocument"
          require "refresh retains the admitted canonical URI"
            ((← IO.ofExcept <| document.getObjValAs? String "uri") == uri)
    finally
      releaseBarrier
      releaseRead
      let some _ ← Beam.waitTaskWithTimeout task 5000
        | throw <| IO.userError "refresh fixture left a source read running"
      if let some newer ← newerTask?.get then
        let some _ ← Beam.waitTaskWithTimeout newer 5000
          | throw <| IO.userError "refresh fixture left a newer sync running"

private def checkRefreshFencesOlderRead : IO Unit := withScratchDir fun root => do
  let path := root / "Refresh.lean"
  IO.FS.writeFile path "def admittedFixture : Nat := 1\n"
  let (readSource, readEntered, releaseRead) ← heldSourceRead path
  withDocumentAdmissionSession root (readSource := readSource) fun runtime writes => do
    let older ← IO.asTask (prio := .dedicated) <| runtime.dispatchRequest {
      workspaceId? := some "document-admission"
      payload := .updateFile { path := path.toString }
    }
    try
      let some (some ()) ← Beam.waitTaskWithTimeout readEntered 5000
        | throw <| IO.userError "older source read did not capture its admitted contents"
      IO.FS.writeFile path "def refreshedFixture : Nat := 2\n"
      require "current refresh completes while an older read is held" (← runtime.dispatchRequest {
        workspaceId? := some "document-admission"
        payload := .refreshFile { path := path.toString }
      }).ok
      let before ← runtime.state.atomically do
        let some workspace := (← get).workspaces.get? "document-admission"
          | throw <| IO.userError "older-read fixture workspace is missing"
        let some session := workspace.lean.session?
          | throw <| IO.userError "older-read fixture session is missing"
        DocumentState.requireDocState session.docs (sessionUri path)
      let sent ← writes.get
      releaseRead
      let some (.ok response) ← Beam.waitTaskWithTimeout older 5000
        | throw <| IO.userError "older admitted read did not finish"
      let some error := response.error?
        | throw <| IO.userError "old admission survived refresh"
      require "current refresh rejects the older admission" (error.code == "contentModified")
      requireJsonString "refresh retains a typed admission failure" "reason"
        "documentAdmissionExpired" (← requireErrorData "older refresh admission" error)
      require "older read sends no document operations after refresh" ((← writes.get) == sent)
      runtime.state.atomically do
        let some workspace := (← get).workspaces.get? "document-admission"
          | throw <| IO.userError "older-read fixture workspace is missing"
        let some session := workspace.lean.session?
          | throw <| IO.userError "older-read fixture session is missing"
        let current ← DocumentState.requireDocState session.docs (sessionUri path)
        require "older read preserves the refreshed basis and contents"
          (DocumentState.basis current == DocumentState.basis before &&
            current.rawSourceHash == before.rawSourceHash &&
            current.syncSnapshotSeq == before.syncSnapshotSeq)
        require "refresh and old-read scopes release their own permits"
          workspace.documents.entries.isEmpty
    finally
      releaseRead
      let some _ ← Beam.waitTaskWithTimeout older 5000
        | throw <| IO.userError "older-read fixture left a source read running"

def cases : Array (Case (IO Unit)) := #[
  ⟨"broker.document-admission.document-admission", checkDocumentAdmission⟩,
  ⟨"broker.document-admission.document-source-inputs", checkDocumentSourceInputs⟩,
  ⟨"broker.document-admission.source-encoding", checkSourceEncoding⟩,
  ⟨"broker.document-admission.source-observation-failures", checkSourceObservationFailures⟩,
  ⟨"broker.document-admission.document-admission-before-read", checkDocumentAdmissionBeforeRead⟩,
  ⟨"broker.document-admission.refresh-admitted-identity", checkRefreshAdmittedIdentity⟩,
  ⟨"broker.document-admission.refresh-admitted-identity-newerupdate", checkRefreshAdmittedIdentity .newerUpdate⟩,
  ⟨"broker.document-admission.refresh-admitted-identity-pendingsync", checkRefreshAdmittedIdentity .pendingSync⟩,
  ⟨"broker.document-admission.refresh-fences-older-read", checkRefreshFencesOlderRead⟩
]

end BeamTest.Broker.DocumentAdmissionTest
