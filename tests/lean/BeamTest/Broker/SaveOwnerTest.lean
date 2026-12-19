/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Broker.Server
import BeamTest.Case
import BeamTest.Assert
import BeamTest.Fixture
import BeamTest.Broker.Backend
import Beam.Task

open Lean Beam.Broker BeamTest.Assert
open BeamTest.Broker (workerArtifactPaths)
open BeamTest.Fixture (waitForPath)

namespace BeamTest.Broker.SaveOwnerTest

private def workspaceId : WorkspaceId := "save-owner-test"

private def call (server : ServerRuntime) (payload : RequestPayload) : IO Response :=
  server.dispatchRequest { payload, workspaceId? := some workspaceId }

private def result (response : Response) : IO Json := do
  require s!"expected success: {(toJson response).compress}" response.ok
  pure <| response.result?.getD Json.null

private def artifactPaths (saved : SaveOleanResult) : Array System.FilePath := Id.run do
  let mut paths := #[saved.olean, saved.ilean, saved.c, saved.trace]
  for path? in #[saved.oleanServer?, saved.oleanPrivate?, saved.ir?, saved.irSig?, saved.bc?] do
    if let some path := path? then paths := paths.push path
  return paths.map System.FilePath.mk

private structure CheckpointFile where
  path : System.FilePath
  contents : ByteArray
  modified : IO.FS.SystemTime

private def snapshotFiles (paths : Array System.FilePath) : IO (Array CheckpointFile) :=
  paths.mapM fun path => do
    pure { path, contents := ← IO.FS.readBinFile path, modified := (← path.metadata).modified }

private def snapshotCheckpoint (saved : SaveOleanResult) : IO (Array CheckpointFile) :=
  snapshotFiles (artifactPaths saved)

private def requireCheckpointUnchanged (prior : Array CheckpointFile) : IO Unit := do
  for file in prior do
    require s!"precommit refusal changed checkpoint bytes: {file.path}"
      ((← IO.FS.readBinFile file.path) == file.contents)
    require s!"precommit refusal rewrote checkpoint: {file.path}"
      ((← file.path.metadata).modified == file.modified)

private def requireCheckpointBytesUnchanged (prior : Array CheckpointFile) : IO Unit := do
  for file in prior do
    require s!"late private completion changed canonical bytes: {file.path}"
      ((← IO.FS.readBinFile file.path) == file.contents)

private def requireCanonicalPresent (saved : SaveOleanResult) : IO Unit := do
  for path in artifactPaths saved do
    require s!"committed receipt artifact is absent: {path}" ((← path.metadata).type == .file)

private def requirePrivateRetention (saved : SaveOleanResult) (retained : Bool) : IO Unit := do
  let mut directories : Array System.FilePath := #[]
  let mut claims : Array System.FilePath := #[]
  for path in artifactPaths saved do
    for entry in ← (path.parent.getD ".").readDir do
      if entry.fileName.startsWith ".beam-publication-" then
        if entry.fileName.endsWith ".claim" then
          if !claims.contains entry.path then claims := claims.push entry.path
        else
          if !directories.contains entry.path then directories := directories.push entry.path
  let expected := if retained then (artifactPaths saved).size else 0
  require "private preparation retained the wrong number of directories"
    (directories.size == expected)
  require "private preparation retained the wrong number of claims" (claims.size == expected)
  for directory in directories do
    require "unsettled private directory lost its exclusive claim"
      (claims.contains (System.FilePath.mk (directory.toString ++ ".claim")))

private def session (server : ServerRuntime) : IO Session :=
  server.withState do
    let some workspace := (← get).workspaces.get? workspaceId
      | throw <| IO.userError "missing fixture workspace"
    let some current := workspace.lean.session?
      | throw <| IO.userError "missing fixture backend"
    pure current

private def doc (server : ServerRuntime) (uri : String) : IO DocState := do
  DocumentState.requireDocState (← session server).docs uri

private def waitForGate (gate : System.FilePath) : IO Unit := do
  let deadline := (← IO.monoMsNow) + 20000
  repeat
    if (← (gate / "entered").pathExists) || (← (gate / "entered.json").pathExists) then return
    require "save did not reach its preparation gate" ((← IO.monoMsNow) < deadline)
    IO.sleep 10

private def requireNoAdmissions (server : ServerRuntime) : IO Unit :=
  server.withState do
    let some workspace := (← get).workspaces.get? workspaceId
      | throw <| IO.userError "missing fixture workspace"
    require "completed request leaked document admission" workspace.documents.entries.isEmpty

/-- Pause a real admitted request before source reading, without adding a production test hook. -/
private def delayedAdmission (description : Beam.Runtime.Description) (root gate : System.FilePath) :
    IO Unit := do
  let config := BrokerConfig.ofRuntime root description
  let armed ← Std.Mutex.new false
  let server ← ServerRuntime.create config workspaceId (admission? := some fun _ => do
    let pause ← armed.atomically do
      let value ← get
      set false
      pure value
    if pause then
      IO.FS.writeFile (gate / "entered") ""
      let deadline := (← IO.monoMsNow) + 20000
      repeat
        if ← (gate / "release").pathExists then break
        require "delayed admission gate timed out" ((← IO.monoMsNow) < deadline)
        IO.sleep 10
    pure <| .ok config)
  try
    discard <| result (← call server (.syncFile { path := "Main.lean" }))
    armed.atomically (set true)
    let pending ← Beam.dedicatedTask <|
      call server (.updateFile { path := "Main.lean" })
    try
      waitForGate gate
      requireJsonBool "close-save completes while an old admission is paused" "closed" true
        (← result (← call server (.close { path := "Main.lean", saveArtifacts? := some true })))
      -- A genuinely new request may reopen, even before the old scope releases its permit.
      discard <| result (← call server (.syncFile { path := "Main.lean" }))
      let uri := sessionUri (root / "Main.lean")
      let before ← doc server uri
      IO.FS.writeFile (gate / "release") ""
      let response ← IO.ofExcept pending.get
      let some error := response.error? | throw <| IO.userError "old admission reopened the file"
      requireJsonString "old request retains its captured permit" "reason" "documentAdmissionExpired"
        (error.data?.getD Json.null)
      require "old cleanup preserved the new document"
        (DocumentState.basis (← doc server uri) == DocumentState.basis before)
      requireNoAdmissions server
    finally
      IO.FS.writeFile (gate / "release") ""
      discard <| IO.ofExcept pending.get
  finally
    server.close

/-- A worker's settled rejection must preserve this document and unrelated continuations. -/
private def rejectedClose (description : Beam.Runtime.Description) (root : System.FilePath) :
    IO Unit := do
  IO.FS.writeFile (root / "Main.lean") "def broken : Nat := \"broken\"\n"
  IO.FS.writeFile (root / "Other.lean") "example : True := by\n  trivial\n"
  let server ← ServerRuntime.create (BrokerConfig.ofRuntime root description) workspaceId
  try
    discard <| result (← call server (.syncFile { path := "Main.lean" }))
    let other ← result (← call server (.syncFile { path := "Other.lean" }))
    let version : Nat ← IO.ofExcept <| other.getObjValAs? Nat "version"
    let seed ← result (← call server (.runAt {
      path := "Other.lean", version? := some version, line := 1, character := 2
      text := "skip", storeHandle? := some true
    }))
    let handle : Handle ← IO.ofExcept <| seed.getObjValAs? Handle "handle"
    let original ← session server
    let uri := sessionUri (root / "Main.lean")
    let before ← doc server uri
    let artifact := root / ".lake" / "build" / "lib" / "lean" / "Main.olean"
    IO.FS.createDirAll (artifact.parent.getD root)
    IO.FS.writeFile artifact "prior checkpoint"
    let response ← call server (.close { path := "Main.lean", saveArtifacts? := some true })
    let some error := response.error? | throw <| IO.userError "broken document was saved"
    require "document errors remain invalidParams" (error.code == "invalidParams")
    let sync ← requireObjVal "rejected save" "sync" (error.data?.getD Json.null)
    let readiness ← requireObjVal "rejected save sync" "readiness" sync
    requireJsonBool "blocking readiness remains false" "saveReady" false readiness
    let blocking : Nat ← IO.ofExcept <| readiness.getObjValAs? Nat "blockingErrorCount"
    require "readiness retains blocking Lean errors" (blocking > 0)
    require "completed progress survives rejection" (response.fileProgress?.any (·.done))
    require "readiness rejection precedes artifact publication"
      ((← IO.FS.readFile artifact) == "prior checkpoint")
    require "settled rejection preserves the backend" ((← session server).epoch == original.epoch)
    require "settled rejection preserves the document"
      (DocumentState.basis (← doc server uri) == DocumentState.basis before)
    requireNoAdmissions server
    requireJsonBool "unrelated continuation survives rejected close-save" "success" true
      (← result (← call server (.runWith { path := "Other.lean", handle, text := "trivial" })))
    -- Close before changing the source outside the broker, then synchronize the repaired file.
    discard <| result (← call server (.close { path := "Main.lean" }))
    IO.FS.writeFile (root / "Main.lean") "def repaired : Nat := 42\n"
    discard <| result (← call server (.syncFile { path := "Main.lean" }))
    requireJsonBool "repaired document can close-save" "closed" true
      (← result (← call server (.close { path := "Main.lean", saveArtifacts? := some true })))
    require "successful retry removes the repaired document" (!(← session server).docs.contains uri)
    require "retry retains the original backend" ((← session server).epoch == original.epoch)
    requireJsonBool "unrelated continuation survives successful retry" "success" true
      (← result (← call server (.runWith { path := "Other.lean", handle, text := "trivial" })))
  finally
    server.close

/-- Inject router replies at the existing stream boundary, before a worker task is launched. -/
private def completionReply (description : Beam.Runtime.Description) (root : System.FilePath)
    (case : String) (closeAfter : Bool) : IO Unit := do
  let workerCrash := case == "remote-worker-crashed" || case == "cancelled-remote-worker-crashed"
  let backend ← Backend.new (saves := true)
  let server ← ServerRuntime.create (BrokerConfig.ofRuntime root description) workspaceId
    (backend := { launch := backend.launch })
  try
    discard <| result (← call server (.syncFile { path := "Main.lean" }))
    IO.FS.writeFile (root / "Other.lean") "example : True := by\n  trivial\n"
    let other ← result (← call server (.syncFile { path := "Other.lean" }))
    let version : Nat ← IO.ofExcept <| other.getObjValAs? Nat "version"
    let seed ← result (← call server (.runAt {
      path := "Other.lean", version? := some version, line := 1, character := 2
      text := "skip", storeHandle? := some true
    }))
    let handle : Handle ← IO.ofExcept <| seed.getObjValAs? Handle "handle"
    let saved : SaveOleanResult ← IO.ofExcept <| fromJson?
      (← result (← call server (.saveOlean { path := "Main.lean" })))
    let prior ← snapshotCheckpoint saved
    let original ← session server
    let uri := sessionUri (root / "Main.lean")
    let before ← doc server uri
    let intercepted ← IO.mkRef false
    server.withState do
      let state ← get
      let some workspace := state.workspaces.get? workspaceId
        | throw <| IO.userError "missing fixture workspace"
      let some current := workspace.lean.session?
        | throw <| IO.userError "missing fixture backend"
      let current := { current with stdin := { current.stdin with putStr := fun text => do
        if !text.contains saveArtifactsMethod then
          current.stdin.putStr text
          return
        intercepted.set true
        let entries ← current.pending.snapshotEntries
        require "save reply fixture expects one pending request" (entries.size == 1)
        let some (id, request) := entries[0]?
          | throw <| IO.userError "missing intercepted save request"
        discard <| current.pending.remove id
        if case == "cancelled-handler-failure" || case == "cancelled-remote-owner-loss" ||
            case == "cancelled-remote-worker-crashed" then
          let some _ ← ActiveRequestRegistry.markCancelled server.activeRequests
              (some workspaceId) "completion-reply"
            | throw <| IO.userError "missing save caller cancellation identity"
          pure ()
        if case == "remote-invalid-params" then
          request.resolveError .invalidParams "bare remote parameter rejection"
        else if workerCrash then
          request.resolveError .workerCrashed "worker crashed during private save completion"
        else if case == "remote-owner-loss" || case == "cancelled-remote-owner-loss" then
          request.resolveError .contentModified "file worker terminated"
        else if case == "remote-cancelled" then
          request.resolveError .requestCancelled "completion acknowledgement suppressed"
        else if case == "malformed-completion" then
          -- An old success payload is not a completion acknowledgement.
          request.resolveResponse <| toJson ({ version := 1, textHash := 0 } :
            Beam.LSP.Save.SaveArtifactsResult)
        else
          request.resolveResponse <| toJson (Beam.LSP.Save.SaveArtifactsCompletion.failure
            .internalError "completed handler failure")
      }}
      set { state with workspaces := state.workspaces.insert workspaceId {
        workspace with lean := { workspace.lean with session? := some current } } }
    let response ← server.dispatchRequest {
      payload := if closeAfter then .close { path := "Main.lean", saveArtifacts? := some true }
        else .saveOlean { path := "Main.lean" }
      workspaceId? := some workspaceId, clientRequestId? := some "completion-reply"
    }
    require "fixture did not intercept the save reply" (← intercepted.get)
    let some error := response.error? | throw <| IO.userError "injected save failure succeeded"
    let expected := if case == "remote-invalid-params" then "invalidParams"
      else if case == "remote-owner-loss" then "contentModified"
      else if case == "remote-worker-crashed" then "workerCrashed"
      else if case == "cancelled-handler-failure" || case == "cancelled-remote-owner-loss" ||
          case == "cancelled-remote-worker-crashed" || case == "remote-cancelled" then "requestCancelled"
      else "internalError"
    require "save reply preserves public error presentation" (error.code == expected)
    require "save failure preserves barrier progress" (response.fileProgress?.any (·.done))
    let settled := case == "handler-failure" || case == "cancelled-handler-failure"
    require "private preparation reply preserves the backend"
      ((← session server).epoch == original.epoch)
    require "private preparation reply preserves the accepted document"
      (DocumentState.basis (← doc server uri) == DocumentState.basis before)
    if workerCrash then
      let error? := (← doc server uri).workerError?
      require "private save records worker failure before cancellation presentation"
        (error?.map (·.code) == some "workerCrashed" &&
         error?.map (·.message) == some "worker crashed during private save completion")
    requireCheckpointUnchanged prior
    requirePrivateRetention saved (!settled)
    requireNoAdmissions server
    requireJsonBool "unrelated continuation survives private preparation reply" "success" true
      (← result (← call server (.runWith { path := "Other.lean", handle, text := "trivial" })))
  finally
    server.close

/-- Failed cleanup after an accepted preparation reply must preserve the canonical checkpoint. The
fault makes the helper's own job directory unremovable, so this case removes it. -/
private def preparationCleanupFailure (description : Beam.Runtime.Description)
    (root gate : System.FilePath) : IO Unit := do
  let server ← ServerRuntime.create (BrokerConfig.ofRuntime root description) workspaceId
  let retained? ← IO.mkRef (none : Option (System.FilePath × System.FilePath))
  try
    discard <| result (← call server (.syncFile { path := "Main.lean" }))
    let saved : SaveOleanResult ← IO.ofExcept <| fromJson?
      (← result (← call server (.saveOlean { path := "Main.lean" })))
    let prior ← snapshotCheckpoint saved
    let original ← session server
    let uri := sessionUri (root / "Main.lean")
    let before ← doc server uri
    IO.FS.writeFile (gate / "enabled") ""
    let pending ← Beam.dedicatedTask <|
      call server (.saveOlean { path := "Main.lean" })
    try
      waitForGate gate
      let entered ← IO.ofExcept <| Json.parse (← Beam.readPublishedFile (gate / "entered"))
      let job : System.FilePath ← IO.ofExcept <| entered.getObjValAs? System.FilePath "job"
      let some temporaryRoot ← IO.getEnv "TMPDIR" | throw <| IO.userError "the engine has no TMPDIR"
      let some temporary := job.parent | throw <| IO.userError s!"helper job has no parent: {job}"
      require "cleanup fault must stay in the engine's temporary root"
        (job.fileName == some "job" &&
         (← IO.FS.realPath (temporary.parent.getD ".")) == (← IO.FS.realPath temporaryRoot))
      let obstacle := job / "cleanup-denied"
      IO.FS.createDir obstacle
      retained?.set (some (temporary, obstacle))
      IO.FS.writeFile (obstacle / "owned") "fixture-owned cleanup obstacle\n"
      IO.setAccessRights obstacle {}
      if (← obstacle.readDir.toBaseIO) matches .ok _ then
        hostSkip "unprivileged" "host privileges bypass the mode-000 directory"
      IO.FS.writeFile (gate / "release") ""
      let response ← IO.ofExcept pending.get
      let some error := response.error? | throw <| IO.userError "cleanup failure committed a save"
      require "cleanup failure remains an internal error" (error.code == "internalError")
      let info := error.data?.getD Json.null
      requireJsonString "cleanup classification" "reason" "helperCleanupFailed" info
      let cleanup ← requireObjVal "helper failure" "cleanup" info
      discard <| requireObjVal "directory failure" "temporaryDirectory" cleanup
      let outcome ← requireObjVal "helper failure" "operationOutcome" info
      requireJsonString "save preparation completed" "status" "succeeded" outcome
      let receipt ← requireObjVal "helper failure" "operationResponse" info
      requireJsonBool "accepted preparation response retained" "ok" true receipt
      requireCheckpointUnchanged prior
      requirePrivateRetention saved false
      require "cleanup failure preserves the backend" ((← session server).epoch == original.epoch)
      let after ← doc server uri
      require "cleanup failure preserves the document and checkpoint association"
        (DocumentState.basis after == DocumentState.basis before &&
         after.checkpointedVersion? == before.checkpointedVersion?)
      requireNoAdmissions server
    finally
      IO.FS.writeFile (gate / "release") ""
      discard <| IO.ofExcept pending.get
  finally
    try
      if let some (temporary, obstacle) ← retained?.get then
        IO.setAccessRights obstacle { user := { read := true, write := true, execution := true } }
        IO.FS.removeDirAll temporary
    finally
      server.close

private def cancelledPreparation (description : Beam.Runtime.Description)
    (root gate : System.FilePath) (closeAfter : Bool) : IO Unit := do
  let server ← ServerRuntime.create (BrokerConfig.ofRuntime root description) workspaceId
  try
    discard <| result (← call server (.syncFile { path := "Main.lean" }))
    IO.FS.writeFile (root / "Other.lean") "example : True := by\n  trivial\n"
    let other ← result (← call server (.syncFile { path := "Other.lean" }))
    let version : Nat ← IO.ofExcept <| other.getObjValAs? Nat "version"
    let seed ← result (← call server (.runAt {
      path := "Other.lean", version? := some version, line := 1, character := 2
      text := "skip", storeHandle? := some true
    }))
    let handle : Handle ← IO.ofExcept <| seed.getObjValAs? Handle "handle"
    let saved : SaveOleanResult ← IO.ofExcept <| fromJson?
      (← result (← call server (.saveOlean { path := "Main.lean" })))
    let hashes := (artifactPaths saved).map (·.addExtension "hash")
    for path in hashes do IO.FS.writeFile path s!"prior cached hash: {path}"
    let prior ← snapshotFiles ((artifactPaths saved) ++ hashes)
    let original ← session server
    let uri := sessionUri (root / "Main.lean")
    let before ← doc server uri
    let cancellations ← IO.mkRef (0 : Nat)
    server.withState do
      let state ← get
      let some workspace := state.workspaces.get? workspaceId
        | throw <| IO.userError "missing cancellation fixture workspace"
      let current := { original with stdin := { original.stdin with putStr := fun text => do
        if text.contains "$/cancelRequest" then cancellations.modify (· + 1)
        original.stdin.putStr text
      }}
      set { state with workspaces := state.workspaces.insert workspaceId {
        workspace with lean := { workspace.lean with session? := some current } } }
    IO.FS.writeFile (gate / "enabled") ""
    let handleRef ← IO.mkRef (none : Option RequestHandle)
    let payload : RequestPayload := if closeAfter then .close { path := "Main.lean", saveArtifacts? := some true }
      else .saveOlean { path := "Main.lean" }
    let pending ← Beam.dedicatedTask <|
      server.dispatchRequestWithHandle {
        payload, workspaceId? := some workspaceId, clientRequestId? := some "cancel-prepared"
      }
        (fun active => handleRef.set (some active) *> pure true)
    try
      let deadline := (← IO.monoMsNow) + 20000
      repeat
        if ← (gate / "entered.json").pathExists then break
        require "worker did not reach the post-serialization gate" ((← IO.monoMsNow) < deadline)
        IO.sleep 10
      let entered ← IO.ofExcept <| Json.parse (← Beam.readPublishedFile (gate / "entered.json"))
      requireJsonString "worker gate phase" "phase" "after-serialization" entered
      let params : Beam.LSP.Save.SaveArtifactsParams ←
        IO.ofExcept <| fromJson? (← requireObjVal "worker gate" "params" entered)
      let privatePaths := workerArtifactPaths params
      for path in privatePaths do
        require "real worker did not finish a private output before cancellation"
          ((← path.metadata).type == .file)
      let some active ← handleRef.get | throw <| IO.userError "missing public cancellation handle"
      require "public cancellation was not accepted" (← active.cancel)
      require "cancelled save completed before its producer settled"
        ((← Beam.waitTaskWithTimeout pending 100).isNone)
      requireJsonBool "sibling continuation progresses while cancelled producer is held" "success" true
        (← result (← call server (.runWith {
          path := "Other.lean", handle, text := "skip", linear? := some false
        })))
      if closeAfter then
        let conflict ← call server (.syncFile { path := "Main.lean" })
        let some error := conflict.error? | throw <| IO.userError "cancel released reservation early"
        requireJsonString "cancellation retains close reservation" "reason" "documentClosing"
          (error.data?.getD Json.null)
      IO.FS.writeFile (gate / "release") ""
      let response ← IO.ofExcept pending.get
      IO.FS.writeFile (gate / "response.json") (toJson response).pretty
      let some error := response.error? | throw <| IO.userError "cancelled preparation committed"
      require "preparation cancellation lost public precedence" (error.code == "requestCancelled")
      requireCheckpointUnchanged prior
      requirePrivateRetention saved false
      for path in privatePaths do
        require "private candidate has an indexable artifact extension" (path.toString.endsWith ".candidate")
      require "caller cancellation reached the private worker" ((← cancellations.get) == 0)
      require "cancelled preparation replaced healthy backend" ((← session server).epoch == original.epoch)
      require "cancelled preparation changed accepted document"
        (DocumentState.basis (← doc server uri) == DocumentState.basis before)
      requireNoAdmissions server
      requireJsonBool "sibling continuation survives deferred cancellation" "success" true
        (← result (← call server (.runWith { path := "Other.lean", handle, text := "trivial" })))
    finally
      IO.FS.writeFile (gate / "release") ""
      discard <| Beam.waitTaskWithTimeout pending 20000
  finally
    IO.FS.writeFile (gate / "release") ""
    server.close

private def uncertainWrite (description : Beam.Runtime.Description) (root gate : System.FilePath)
    (case : String) (closeAfter : Bool) : IO Unit := do
  let server ← ServerRuntime.create (BrokerConfig.ofRuntime root description) workspaceId
  try
    discard <| result (← call server (.syncFile { path := "Main.lean" }))
    let saved : SaveOleanResult ← IO.ofExcept <| fromJson?
      (← result (← call server (.saveOlean { path := "Main.lean" })))
    let prior ← snapshotCheckpoint saved
    let original ← session server
    IO.FS.writeFile (gate / "enabled") ""
    let pending ← Beam.dedicatedTask <|
      call server (if closeAfter then .close { path := "Main.lean", saveArtifacts? := some true }
        else .saveOlean { path := "Main.lean" })
    try
      waitForGate gate
      let method := if case == "uncertain-close" then "textDocument/didClose" else saveArtifactsMethod
      let delivered ← IO.mkRef false
      let requestWritten ← IO.mkRef false
      server.withState do
        let state ← get
        let some workspace := state.workspaces.get? workspaceId
          | throw <| IO.userError "missing fixture workspace"
        let some current := workspace.lean.session?
          | throw <| IO.userError "missing fixture backend"
        let current := { current with stdin := { current.stdin with
          putStr := fun text => do
            current.stdin.putStr text
            if text.contains method then
              requestWritten.set true
              if case != "uncertain-save-flush" then
                current.stdin.flush
                delivered.set true
                throw <| IO.userError "controlled failure after backend write"
          flush := do
            current.stdin.flush
            if case == "uncertain-save-flush" && (← requestWritten.get) then
              delivered.set true
              throw <| IO.userError "controlled failure after backend flush"
        }}
        set { state with workspaces := state.workspaces.insert workspaceId {
          workspace with lean := { workspace.lean with session? := some current } } }
      IO.FS.writeFile (gate / "release") ""
      let response ← IO.ofExcept pending.get
      require "fixture did not exercise backend write uncertainty" (← delivered.get)
      require "fixture did not reach the selected request" (← requestWritten.get)
      let some error := response.error? | throw <| IO.userError "uncertain write returned success"
      require "write error remains typed" (error.code == "internalError")
      if case == "uncertain-close" then
        let data := error.data?.getD Json.null
        requireFieldAbsent "uncertain delivery does not assert closed=false" "closed" data
        let savedJson ← requireObjVal "postcommit failure" "saved" data
        requireJsonInt "checkpoint remains committed" "version" 1 savedJson
        let saved : SaveOleanResult ← IO.ofExcept <| fromJson? savedJson
        requireCanonicalPresent saved
      else
        requireFieldAbsent "preparation write failure has no saved receipt" "saved"
          (error.data?.getD (Json.mkObj []))
        requireCheckpointUnchanged prior
      match ← original.proc.observe with
      | some (.exited _) => pure ()
      | _ => throw <| IO.userError "uncertain backend effect was not settled"
      requireNoAdmissions server
      discard <| result (← call server (.syncFile { path := "Main.lean" }))
      require "recovery must use a different backend" ((← session server).epoch != original.epoch)
    finally
      IO.FS.writeFile (gate / "release") ""
      discard <| IO.ofExcept pending.get
  finally
    server.close

/-- A producer retired after uncertain delivery must not publish after its replacement saves. -/
private def latePrivateCompletion (description : Beam.Runtime.Description)
    (root gate : System.FilePath) : IO Unit := do
  let sourceA := "def savedValue : Nat := 11\n"
  let sourceB := "def savedValue : Nat := 22\n"
  IO.FS.writeFile (root / "Main.lean") sourceA
  let server ← ServerRuntime.create (BrokerConfig.ofRuntime root description) workspaceId
  let original? ← IO.mkRef (none : Option Session)
  let oldTask? ← IO.mkRef (none : Option (Task (Except IO.Error Response)))
  let gateEntered ← IO.mkRef false
  try
    discard <| result (← call server (.syncFile { path := "Main.lean" }))
    let original ← session server
    original?.set (some original)
    let faultArmed ← IO.mkRef false
    let failedWaits ← IO.mkRef (0 : Nat)
    let signals ← IO.mkRef (0 : Nat)
    let delivered ← IO.mkRef false
    let controlled ← BackendProcess.create original.proc.pid
      (do
        if ← faultArmed.get then
          failedWaits.modify (· + 1)
          throw <| IO.userError "controlled save-owner process wait failure"
        pure none)
      (signals.modify (· + 1))
    server.withState do
      let state ← get
      let some workspace := state.workspaces.get? workspaceId
        | throw <| IO.userError "missing save-owner workspace"
      let current := { original with
        proc := controlled
        stdin := { original.stdin with putStr := fun text => do
          original.stdin.putStr text
          if text.contains saveArtifactsMethod then
            original.stdin.flush
            delivered.set true
            require "old save did not reach its pre-handler gate"
              (← waitForPath (gate / "entered.json"))
            gateEntered.set true
            faultArmed.set true
            throw <| IO.userError "controlled save-owner failure after request flush"
        }
      }
      set { state with workspaces := state.workspaces.insert workspaceId {
        workspace with lean := { workspace.lean with session? := some current } } }
    let oldTask ← Beam.dedicatedTask <|
      call server (.saveOlean { path := "Main.lean" })
    oldTask?.set (some oldTask)
    let some (.ok failed) ← Beam.waitTaskWithTimeout oldTask 30000
      | throw <| IO.userError "old save did not unwind after the uncertain wait"
    require "old save request was not delivered" (← delivered.get)
    let some error := failed.error? | throw <| IO.userError "uncertain old save unexpectedly succeeded"
    require "unconfirmed old owner failure was not surfaced"
      (error.message.contains "backend process exit was not confirmed" &&
       error.message.contains "controlled save-owner process wait failure")
    let entered ← IO.ofExcept <| Json.parse (← Beam.readPublishedFile (gate / "entered.json"))
    requireJsonString "old save gate" "phase" "before-handler" entered
    let oldWorker ← IO.ofExcept <| (← requireObjVal "old save gate" "workerPid" entered).getInt?
    let params : Beam.LSP.Save.SaveArtifactsParams ←
      IO.ofExcept <| fromJson? (← requireObjVal "old save gate" "params" entered)
    let oldPaths := workerArtifactPaths params
    require "old handler remains held before the replacement is admitted"
      (!(← (gate / "release").pathExists) && !(← (gate / "terminal.json").pathExists))
    for path in oldPaths do
      require s!"held old producer published an artifact: {path}" (!(← path.pathExists))
    require "old backend exited before its held effect was released"
      ((← original.proc.observe).isNone)
    require "uncertain process wait was not retained once" ((← failedWaits.get) == 1)
    require "controlled owner signalled the real process" ((← signals.get) == 0)
    server.withState do
      let some workspace := (← get).workspaces.get? workspaceId
        | throw <| IO.userError "retired save-owner workspace disappeared"
      require "uncertain old session remained admitted" workspace.lean.session?.isNone
      require "old save retained its document scope" workspace.documents.entries.isEmpty

    IO.FS.writeFile (root / "Main.lean") sourceB
    discard <| result (← call server (.syncFile { path := "Main.lean" }))
    let replacement ← session server
    require "replacement backend reused the old epoch" (replacement.epoch != original.epoch)
    let saved : SaveOleanResult ← IO.ofExcept <| fromJson? <|
      ← result (← call server (.saveOlean { path := "Main.lean" }))
    let nextEntry ← IO.ofExcept <| Json.parse (← Beam.readPublishedFile (gate / "replacement-entry.json"))
    let nextParams : Beam.LSP.Save.SaveArtifactsParams ←
      IO.ofExcept <| fromJson? (← requireObjVal "replacement save" "params" nextEntry)
    require "replacement reused abandoned private output paths"
      (!(workerArtifactPaths nextParams).any oldPaths.contains)
    require "abandoned private outputs included canonical destinations"
      (!(artifactPaths saved).any oldPaths.contains)
    let replacementCheckpoint ← snapshotCheckpoint saved
    require "old handler remained held through the replacement save"
      (!(← (gate / "terminal.json").pathExists))
    require "old backend exited before explicit release" ((← original.proc.observe).isNone)

    IO.FS.writeFile (gate / "release") "release after replacement save"
    require "old producer did not reach its terminal result"
      (← waitForPath (gate / "terminal.json"))
    let terminal ← IO.ofExcept <| Json.parse (← Beam.readPublishedFile (gate / "terminal.json"))
    requireJsonInt "late completion worker" "workerPid" oldWorker terminal
    let outcome ← IO.ofExcept <| terminal.getObjVal? "outcome"
    let completion : Beam.LSP.Save.SaveArtifactsCompletion ←
      IO.ofExcept <| fromJson? (← IO.ofExcept <| outcome.getObjVal? "response")
    match completion with
    | .success completed =>
        require "late handler completion describes the old source"
          (completed.version == params.expectedVersion && completed.textHash == hash sourceA)
    | .failure _ message => throw <| IO.userError s!"old real handler failed after release: {message}"
    for path in oldPaths do
      require s!"late handler did not produce its private output: {path}" ((← path.metadata).type == .file)
    requireCheckpointBytesUnchanged replacementCheckpoint
    require "late completion resurrected the old backend" ((← session server).epoch == replacement.epoch)
  finally
    try
      IO.FS.writeFile (gate / "release") "finally release"
      if ← gateEntered.get then discard <| waitForPath (gate / "terminal.json")
      if let some oldTask ← oldTask?.get then discard <| Beam.waitTaskWithTimeout oldTask 5000
      if let some original ← original?.get then
        -- A backend that already exited refuses this write; what must hold is the confirmed exit below.
        discard <| (original.stdin.writeLspNotification
          ({ method := "exit", param := Json.null : JsonRpc.Notification Json })).toBaseIO
        match ← original.proc.waitForExit 2000 with
        | some (.exited _) => pure ()
        | _ =>
          match ← original.proc.terminate 2000 with
          | .exited _ => pure ()
          | .unconfirmed .. => throw <| IO.userError "real save-owner backend cleanup was not confirmed"
    finally
      server.close

private def replyFaults : Array String := #[
  "remote-invalid-params", "remote-owner-loss", "remote-cancelled", "malformed-completion",
  "handler-failure", "cancelled-handler-failure", "cancelled-remote-owner-loss",
  "remote-worker-crashed", "cancelled-remote-worker-crashed"]

/-- What replaces the accepted document a held save was admitted for. -/
private inductive Replacement where
  | workspace
  | backend
  /-- Another runtime accepts the same document, at the same address and local counters. -/
  | otherRuntime
  /-- The same backend accepts the document again: after a close, with changed text, or both. -/
  | document (closeFirst rewrite : Bool)
  deriving BEq

private structure ReplacedOwner where
  name : String
  replacement : Replacement
  /-- Hold the Lake helper before artifact dispatch, not the worker holding its private artifacts. -/
  beforeDispatch : Bool := false
  /-- The replacement's version: identical text reuses it, changed text never does. -/
  version : Nat := 1
  /-- The held save's public error, or none when it still owns its document. -/
  code? : Option String
  documentChanged : Bool := false

/-- Replace the owner of a held save's document: the old save must not finalize into the
replacement, whose state and continuation survive. -/
private def replacedOwner (description : Beam.Runtime.Description) (root gate : System.FilePath)
    (case : ReplacedOwner) : IO Unit := do
  let config := BrokerConfig.ofRuntime root description
  let source := root / "Main.lean"
  let first ← ServerRuntime.create config workspaceId
  let second? ← if case.replacement == .otherRuntime then
      some <$> ServerRuntime.create config workspaceId
    else pure none
  let target := second?.getD first
  let uri := sessionUri source
  try
    discard <| result (← call first (.syncFile { path := "Main.lean" }))
    let saved : SaveOleanResult ← IO.ofExcept <| fromJson?
      (← result (← call first (.saveOlean { path := "Main.lean" })))
    let prior ← snapshotCheckpoint saved
    let original ← session first
    if let some second := second? then
      discard <| result (← call second (.syncFile { path := "Main.lean" }))
      let other ← session second
      require "fixture must reuse address and local counters in distinct runtimes"
        (original.workspaceId == other.workspaceId &&
         original.workspaceGeneration == other.workspaceGeneration &&
         original.epoch == other.epoch &&
         DocumentState.basis (← doc first uri) == DocumentState.basis (← doc second uri))
    IO.FS.writeFile (gate / "enabled") ""
    let pending ← Beam.dedicatedTask <| call first (.saveOlean { path := "Main.lean" })
    try
      waitForGate gate
      unless case.beforeDispatch do
        let entered ← IO.ofExcept <| Json.parse (← Beam.readPublishedFile (gate / "entered.json"))
        let params : Beam.LSP.Save.SaveArtifactsParams ←
          IO.ofExcept <| fromJson? (← requireObjVal "worker gate" "params" entered)
        for path in workerArtifactPaths params do
          require s!"the held worker has not produced {path}" ((← path.metadata).type == .file)
          require s!"the held worker writes to the checkpoint: {path}" (!(artifactPaths saved).contains path)
      match case.replacement with
      | .backend =>
          match ← original.proc.terminate 2000 with
          | .exited _ => pure ()
          | .unconfirmed .. => throw <| IO.userError "fixture backend termination was not confirmed"
      | .workspace =>
          discard <| result (← call first .dropWorkspace)
          match ← first.initWorkspaceWithConfig workspaceId config (some .set) with
          | .ok _ => pure ()
          | .error failure => throw <| IO.userError failure.error.message
      | .otherRuntime => pure ()
      | .document closeFirst rewrite =>
          if closeFirst then discard <| result (← call first (.close { path := "Main.lean" }))
          if rewrite then IO.FS.writeFile source ((← IO.FS.readFile source).replace "11" "22")
      requireCheckpointUnchanged prior
      let sourceBytes ← IO.FS.readBinFile source
      discard <| result (← call target (.syncFile { path := "Main.lean" }))
      let replacement ← session target
      require "only replacing the workspace changes its generation"
        ((replacement.workspaceGeneration != original.workspaceGeneration) == (case.replacement == .workspace))
      if case.replacement == .backend then
        require "restart must change the backend" (replacement.epoch != original.epoch)
      if case.replacement matches .document .. then
        require "replacing a document keeps its backend" (replacement.epoch == original.epoch)
      let before ← doc target uri
      requireEq "replacement version" before.version case.version
      require "replacement starts uncheckpointed" before.checkpointedVersion?.isNone
      let seed ← result (← call target (.runAt {
        path := "Main.lean", version? := some before.version, line := 2, character := 2
        text := "skip", storeHandle? := some true
      }))
      let handle : Handle ← IO.ofExcept <| seed.getObjValAs? Handle "handle"
      IO.FS.writeFile (gate / "release") ""
      let response ← IO.ofExcept pending.get
      match case.code? with
      | none =>
          discard <| result response
          let own ← doc first uri
          require "the first runtime checkpoints its own document" (own.checkpointedVersion? == some own.version)
      | some code =>
          let some error := response.error?
            | throw <| IO.userError "replaced owner incorrectly finalized"
          requireEq "refused save" error.code code
          let data := error.data?.getD (Json.mkObj [])
          requireFieldAbsent "precommit owner loss has no saved receipt" "saved" data
          if case.documentChanged then
            requireJsonString "refused save" "reason" "documentChanged" data
          requireCheckpointUnchanged prior
      if case.beforeDispatch then requirePrivateRetention saved false
      let after ← doc target uri
      require "completion must preserve the other acceptance and its state"
        (DocumentState.basis after == DocumentState.basis before &&
         after.checkpointedVersion?.isNone && after.lastSyncEventSeq == before.lastSyncEventSeq &&
         after.fileProgress? == before.fileProgress?)
      requireJsonBool "replacement continuation survives" "success" true
        (← result (← call target (.runWith { path := "Main.lean", handle, text := "trivial" })))
      require "the refused save changed the source" ((← IO.FS.readBinFile source) == sourceBytes)
    finally
      IO.FS.writeFile (gate / "release") ""
      discard <| IO.ofExcept pending.get
  finally
    first.close
    if let some second := second? then second.close

/-- Run one close-save owner case by name for `tests/py/test_save_finalization.py`. `gate` is the
directory the runtime's children were configured with through `description.childEnv`. -/
def run (description : Beam.Runtime.Description) (root : System.FilePath)
    (case : String) (gate : System.FilePath) : IO Unit := do
  match case with
  | "delayed-admission" => delayedAdmission description root gate
  | "rejected-close" => rejectedClose description root
  | "cancel-prepared-close" | "module-cancel-prepared-close" =>
      cancelledPreparation description root gate (closeAfter := true)
  | "uncertain-close" | "uncertain-save" | "uncertain-save-flush" =>
      uncertainWrite description root gate case (closeAfter := true)
  | _ =>
      require s!"unknown owner case: {case}" (replyFaults.contains case)
      completionReply description root case (closeAfter := true)
  IO.println s!"save owner ({case}): passed"

/-! Registered owner cases: the `save_olean` variants. The close-save variants run through `run` from
`tests/py/test_save_finalization.py` until close-save is decided (D4 F24). -/

private inductive Gate where
  /-- The helper holds before `prepare-save`, or stands in for it (`fakePrepare`). -/
  | helper (fakePrepare : Bool := false)
  /-- The worker's `BeamPrivateSaveGate` plugin holds at `phase`: by default while it has its
  private artifacts, or `before-handler`. -/
  | worker (phase : String := "after-serialization")

/-- An owned project and a real-worker runtime description whose children carry `gate`. The gate
directory is the case's scratch root, which the scenarios receive as `gate`. -/
private def withOwnerCase (gate : Gate) (moduleSource : Bool := false)
    (scenario : Beam.Runtime.Description → System.FilePath → System.FilePath → IO Unit) : IO Unit :=
  BeamTest.Fixture.withScratchDir fun base => do
    let project := base / "project"
    IO.FS.createDirAll project
    let plugin ← BeamTest.Fixture.pluginPath
    -- With the gate plugin as the runtime's plugin, the project loads Beam's own through Lake.
    let serverArgs := match gate with
      | .worker _ => s!"moreGlobalServerArgs = {(toJson #[s!"--plugin={plugin}"]).compress}\n"
      | .helper _ => ""
    IO.FS.writeFile (project / "lakefile.toml") s!"name = \"Main\"\n{serverArgs}[[lean_lib]]\nname = \"Main\"\n"
    IO.FS.writeFile (project / "lean-toolchain")
      (← IO.FS.readFile ((← BeamTest.Fixture.repoRoot) / "lean-toolchain"))
    IO.FS.writeFile (project / "Main.lean")
      ((if moduleSource then "module\npublic " else "") ++ "def bVal : Nat := 11\nexample : True := by\n  trivial\n")
    let gateEnv : Array (String × Option String) := match gate with
      | .helper fakePrepare =>
          #[("BEAM_TEST_SAVE_GATE_DIR", some base.toString), ("BEAM_TEST_SAVE_GATE_OP", some "prepare-save")] ++
            (if fakePrepare then #[("BEAM_TEST_FAKE_PREPARE_SAVE", some "1")] else #[])
      | .worker phase =>
          #[("BEAM_TEST_SAVE_GATE_DIR", some base.toString), ("BEAM_TEST_SAVE_GATE_OP", some "artifacts"),
            ("BEAM_PRIVATE_EFFECT_GATE", some base.toString),
            ("BEAM_PRIVATE_EFFECT_PHASE", some phase)]
    let description : Beam.Runtime.Description := {
      command := (← BeamTest.Fixture.Program.sdk "lean").path.toString
      plugin := ← match gate with
        | .worker _ => BeamTest.Fixture.saveGatePluginPath
        | .helper _ => pure plugin
      daemonBin := ← BeamTest.Fixture.workerLauncher
      toolchain := "save owner"
      identity := ⟨project, "save owner"⟩
      childEnv := gateEnv
    }
    scenario description (← Beam.resolveExistingPath project) base

/-- A save keeps the canonical checkpoint under each completion-reply fault. -/
@[beam_cases inprocess needs "lean-worker"]
def replyFaultCases : Array (Case (IO Unit)) := replyFaults.map fun fault =>
  ⟨s!"broker.save-owner.reply-{fault}", withOwnerCase (.helper (fakePrepare := true)) (scenario := fun description root _ =>
    completionReply description root fault (closeAfter := false))⟩

/-- A save whose artifact request may not have been delivered commits nothing and replaces its backend. -/
@[beam_cases inprocess needs "lean-worker"]
def uncertainWriteCases : Array (Case (IO Unit)) := #["uncertain-save", "uncertain-save-flush"].map fun fault =>
  ⟨s!"broker.save-owner.{fault}", withOwnerCase (.helper) (scenario := fun description root gate =>
    uncertainWrite description root gate fault (closeAfter := false))⟩

/-- A cancelled save settles its prepared private artifacts, for a plain and a `module` source. -/
@[beam_cases inprocess needs "lean-worker"]
def cancelledSaveCases : Array (Case (IO Unit)) := #[("", false), ("module-", true)].map fun (prefix_, moduleSource) =>
  ⟨s!"broker.save-owner.{prefix_}cancel-prepared-save", withOwnerCase .worker moduleSource fun description root gate =>
    cancelledPreparation description root gate (closeAfter := false)⟩

/-- Closing or stopping the held worker can reject its request before the broker's own document
check, so only a save that reaches that check names `documentChanged`. -/
private def replacedOwners : Array ReplacedOwner := #[
  { name := "workspace-replace", replacement := .workspace, code? := some "contentModified" },
  { name := "backend-restart", replacement := .backend, code? := some "workerExited" },
  { name := "distinct-runtime", replacement := .otherRuntime, code? := none },
  { name := "document-update", replacement := .document (closeFirst := false) (rewrite := true)
    version := 2, code? := some "contentModified", documentChanged := true },
  { name := "document-reopen", replacement := .document (closeFirst := true) (rewrite := true)
    version := 2, code? := some "contentModified" },
  { name := "document-reopen-identical", replacement := .document (closeFirst := true) (rewrite := false)
    code? := some "contentModified" },
  { name := "document-reopen-before-dispatch", replacement := .document (closeFirst := true) (rewrite := false)
    beforeDispatch := true, code? := some "contentModified", documentChanged := true }
]

/-- A held save cannot finalize into whatever replaced the document it was admitted for. -/
@[beam_cases inprocess needs "lean-worker"]
def replacedOwnerCases : Array (Case (IO Unit)) := replacedOwners.map fun case =>
  ⟨s!"broker.save-owner.{case.name}",
    withOwnerCase (if case.beforeDispatch then .helper else .worker) (scenario := fun description root gate =>
      replacedOwner description root gate case)⟩

@[beam_case inprocess "broker.save-owner.late-private-completion" needs "lean-worker"]
def latePrivateCompletionCase : IO Unit :=
  withOwnerCase (.worker "before-handler") (scenario := latePrivateCompletion)

@[beam_case inprocess "broker.save-owner.preparation-cleanup-failure" needs "lean-worker" "unprivileged" on posix]
def preparationCleanupFailureCase : IO Unit :=
  withOwnerCase .helper (scenario := preparationCleanupFailure)

end BeamTest.Broker.SaveOwnerTest
