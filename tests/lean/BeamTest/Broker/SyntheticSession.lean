/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.Broker.Server

open Lean Beam.Broker

/-!
An in-memory stand-in for the Lean router, for cases whose subject is how the broker handles worker
replies rather than what Lean computes. Cases that need real elaboration keep a real worker.
-/

namespace BeamTest.Broker.SyntheticSession

/-- Every output path a worker writes for one save request. -/
def workerArtifactPaths (params : Beam.LSP.Save.SaveArtifactsParams) : Array System.FilePath := Id.run do
  let mut paths := #[params.oleanFile, params.ileanFile, params.cFile]
  if let some modulePaths := params.moduleArtifacts? then
    paths := paths ++ #[modulePaths.oleanServerFile, modulePaths.oleanPrivateFile,
      modulePaths.irFile, modulePaths.irSigFile]
  if let some path := params.bcFile? then paths := paths.push path
  return paths.map System.FilePath.mk

private def documentUri (params : Json) : Except String String :=
  params.getObjVal? "textDocument" >>= (·.getObjValAs? String "uri")

/--
Install the stand-in as `workspaceId`'s backend. Each reply has the product's own type:

- a diagnostics barrier reports the hash of the text the broker last sent for the document;
- an import-basis check reports a current basis;
- `runAt` succeeds, minting a handle only when asked to store one;
- `runWith` succeeds for a handle minted since the document was last opened, and otherwise fails
  with `contentModified`, as a restarted worker does;
- `saveArtifacts`, only when `saves`, writes placeholder artifacts and acknowledges completion.

Any other request fails the case. Cases may wrap the returned session's `stdin` to inject replies.
-/
def install (server : ServerRuntime) (workspaceId : WorkspaceId) (root : System.FilePath)
    (token : String) (saves : Bool := false) : IO Unit := do
  -- Nothing reads the transport: replies resolve pending requests directly.
  let transport := root / ".synthetic-transport"
  IO.FS.writeFile transport ""
  let stream := IO.FS.Stream.ofHandle (← IO.FS.Handle.mk transport .readWrite)
  let capture ← startBackendStderrCapture (← IO.FS.Handle.mk transport .read)
  let pending ← PendingRequestStore.create
  let exitCode ← IO.mkRef (none : Option UInt32)
  let proc ← BackendProcess.create 0 exitCode.get (exitCode.set (some 0))
  let texts ← IO.mkRef ({} : Std.TreeMap String String)
  let liveHandles ← IO.mkRef ({} : Std.TreeMap String (Std.HashSet String))
  let nextHandle ← IO.mkRef (1 : Nat)
  let reply (method : String) (params : Json) (request : PendingRequest) : IO Unit := do
    if method == runWithMethod then
      let params ← IO.ofExcept <| fromJson? (α := Beam.LSP.RunAt.RunWithParams) params
      if ((← liveHandles.get).getD params.textDocument.uri {}).contains params.handle.value then
        request.resolveResponse <| toJson ({} : Beam.LSP.RunAt.Result)
      else
        request.resolveError .contentModified "unknown handle after worker restart"
      return
    let result ← if method == diagnosticsBarrierMethod then do
      let params ← IO.ofExcept <| fromJson? (α := Lean.Lsp.WaitForDiagnosticsParams) params
      let text := (← texts.get).getD params.uri ""
      request.progressRef.set (some { updates := 1, done := true })
      pure <| toJson ({
        version := params.version, hasFatalSnapshot := false,
        saveReadiness := { version := params.version, textHash := hash text }
        : DiagnosticsBarrierResult })
    else if method == importBasisCheckMethod then
      pure <| toJson ({ status := .current } : Beam.LSP.ImportBasis.CheckResult)
    else if method == runAtMethod then do
      let params ← IO.ofExcept <| fromJson? (α := Beam.LSP.RunAt.Params) params
      let handle? ← if params.storeHandle? == some true then do
          let value := s!"synthetic:{← nextHandle.modifyGet fun n => (n, n + 1)}"
          let uri := params.textDocument.uri
          liveHandles.modify fun live => live.insert uri ((live.getD uri {}).insert value)
          pure (some (⟨value⟩ : Beam.LSP.RunAt.Handle))
        else pure none
      pure <| toJson ({ handle? } : Beam.LSP.RunAt.Result)
    else if saves && method == saveArtifactsMethod then do
      let params ← IO.ofExcept <| fromJson? (α := Beam.LSP.Save.SaveArtifactsParams) params
      for path in workerArtifactPaths params do
        if let some parent := path.parent then IO.FS.createDirAll parent
        IO.FS.writeFile path s!"synthetic-artifact:{path.fileName.getD ""}\n"
      let text := (← texts.get).getD params.textDocument.uri ""
      pure <| toJson (Beam.LSP.Save.SaveArtifactsCompletion.success {
        version := params.expectedVersion, textHash := hash text
      })
    else if method == "shutdown" then
      exitCode.set (some 0)
      pure Json.null
    else throw <| IO.userError s!"unexpected synthetic session request: {method}"
    request.resolveResponse result
  let stdin := { stream with flush := pure (), putStr := fun frame => do
    let [_, body] := frame.splitOn "\r\n\r\n"
      | throw <| IO.userError "synthetic session expected one complete LSP frame"
    let message ← IO.ofExcept <| Json.parse body
    let method ← IO.ofExcept <| message.getObjValAs? String "method"
    let params := (message.getObjVal? "params").toOption.getD Json.null
    if method == "textDocument/didOpen" then
      let td ← IO.ofExcept <| params.getObjVal? "textDocument"
      let uri ← IO.ofExcept <| td.getObjValAs? String "uri"
      let text ← IO.ofExcept <| td.getObjValAs? String "text"
      texts.modify (·.insert uri text)
      liveHandles.modify (·.insert uri {})
    else if method == "textDocument/didChange" then
      let uri ← IO.ofExcept <| documentUri params
      let changes ← IO.ofExcept <| params.getObjValAs? (Array Json) "contentChanges"
      if let some text := changes[0]?.bind (·.getObjValAs? String "text" |>.toOption) then
        texts.modify (·.insert uri text)
    else if method == "textDocument/didClose" then
      let uri ← IO.ofExcept <| documentUri params
      texts.modify (·.erase uri)
      liveHandles.modify (·.erase uri)
    else if let .ok requestId := message.getObjValAs? JsonRpc.RequestID "id" then
      -- The broker sends the import-basis capture without awaiting a reply.
      match ← PendingRequestStore.remove pending requestId with
      | some request => reply method params request
      | none =>
          unless method == importBasisCaptureMethod do
            throw <| IO.userError s!"synthetic session request was not registered: {method}"
  }
  server.withState do
    let state ← get
    let some workspace := state.workspaces.get? workspaceId
      | throw <| IO.userError "synthetic session workspace missing"
    let session : Session := {
      workspaceId, workspaceGeneration := workspace.generation, root, epoch := 1,
      sessionToken := token, proc, stdin, stdout := stream, stderrCapture := capture,
      pending, shutdownTimeoutMs := 25
    }
    set { state with workspaces := state.workspaces.insert workspaceId {
      workspace with lean := { nextEpoch := 2, session? := some session } } }

end BeamTest.Broker.SyntheticSession
