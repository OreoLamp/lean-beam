/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.Broker.Server
import BeamTest.Fixture

open Lean Beam.Broker

/-!
An in-memory stand-in for the Lean server, for cases whose subject is how the broker handles worker
replies rather than what Lean computes. It is a `BackendLauncher`: the broker starts it, restarts it
and reads its replies through the same acquisition and reader paths as a real worker, and every
launch is a fresh backend that knows no handle an earlier launch minted. Cases that need real
elaboration keep a real worker.
-/

namespace BeamTest.Broker

/-- One direction of an in-memory byte stream: writes append, and reads block until the buffer can
satisfy them or the writer closes. -/
private structure Pipe where
  state : Std.Mutex (ByteArray × Bool)
  ready : Std.Condvar

private def Pipe.new : IO Pipe := do
  pure { state := ← Std.Mutex.new (.empty, false), ready := ← Std.Condvar.new }

private def Pipe.write (pipe : Pipe) (bytes : ByteArray) : IO Unit := do
  pipe.state.atomically (modify fun (buffer, closed) => (buffer ++ bytes, closed))
  pipe.ready.notifyAll

private def Pipe.close (pipe : Pipe) : IO Unit := do
  pipe.state.atomically (modify fun (buffer, _) => (buffer, true))
  pipe.ready.notifyAll

/-- Remove the prefix `wanted` measures once the buffer holds it; after close, whatever is left. -/
private def Pipe.take (pipe : Pipe) (wanted : ByteArray → Option Nat) : IO ByteArray :=
  pipe.state.atomicallyOnce pipe.ready
    (do let (buffer, closed) ← get; pure (closed || (wanted buffer).isSome))
    (do
      let (buffer, closed) ← get
      let size := ((wanted buffer).getD buffer.size).min buffer.size
      set (buffer.extract size buffer.size, closed)
      pure (buffer.extract 0 size))

/-- The read end, as the broker reads a worker's stdout: `read n` returns `n` bytes unless closed. -/
private def Pipe.reader (pipe : Pipe) : IO.FS.Stream where
  flush := pure ()
  read n := pipe.take fun buffer => if buffer.size ≥ n.toNat then some n.toNat else none
  write _ := throw <| IO.userError "in-memory backend: stdout is read-only"
  getLine := do
    let line ← pipe.take fun buffer => (buffer.findIdx? (· == 10)).map (· + 1)
    let some text := String.fromUTF8? line | throw <| IO.userError "in-memory backend: invalid UTF-8"
    pure text
  putStr _ := throw <| IO.userError "in-memory backend: stdout is read-only"
  isTty := pure false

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
A runtime's in-memory backends. Each launch answers with the product's own reply types:

- `initialize` and `shutdown` as a worker does, except that with `initializes := false` it never
  answers `initialize`; `exit`, or a kill, ends it;
- a diagnostics barrier sends a file-progress notification that line 1 is processing, waits for
  `barrierHold` when given, then reports, after a finished file-progress notification, the hash of
  the text the broker last sent for the document, with CRLF line endings normalized to LF as Lean's
  worker stores it, and `diagnostics` as its current diagnostics;
- an import-basis check reports a current basis; the capture is never answered, as the broker never
  awaits it;
- `runAt` succeeds, minting a handle only when asked to store one;
- `runWith` succeeds for a handle this launch minted since the document was last opened, and
  otherwise fails with `contentModified`, as a restarted worker does;
- `saveArtifacts`, only when `saves`, writes placeholder artifacts and acknowledges completion.

Any other request fails the broker's write, and so the case. Cases may wrap a session's `stdin` to
inject replies.
-/
structure Backend where
  saves : Bool
  initializes : Bool
  /-- Every document's current diagnostics at its diagnostics barrier. -/
  diagnostics : Array Lean.Lsp.Diagnostic
  /-- When given, every diagnostics barrier waits for it after reporting that it is processing. -/
  barrierHold : Option (IO.Promise Unit)
  /-- How many backends the runtime has started: one, plus one per restart. -/
  launches : IO.Ref Nat

/-- A runtime description for in-memory cases. The broker starts nothing it names: the launcher
replaces the Lean server and the Lake helper that would compute its command, so a path here that
anything did start would fail the case. -/
def Backend.description (root : System.FilePath) : Beam.Runtime.Description := {
  command := "in-memory-lean", plugin := root / "in-memory-plugin", daemonBin := root / "in-memory-helper"
  toolchain := "in-memory backend", identity := ⟨root, "in-memory backend"⟩
}

def Backend.new (saves : Bool := false) (initializes : Bool := true)
    (diagnostics : Array Lean.Lsp.Diagnostic := #[]) (barrierHold : Option (IO.Promise Unit) := none) :
    IO Backend := do
  pure { saves, initializes, diagnostics, barrierHold, launches := ← IO.mkRef 0 }

def Backend.launch (backend : Backend) : BackendLauncher := fun config _control => do
  let root := config.root
  backend.launches.modify (· + 1)
  let out ← Pipe.new
  -- The broker captures stderr from a handle; this backend writes none, so an empty file serves.
  let stderrPath := root / s!".backend-stderr-{← backend.launches.get}"
  IO.FS.writeFile stderrPath ""
  let exitCode ← IO.mkRef (none : Option UInt32)
  let finish (code : UInt32) : IO Unit := do
    if (← exitCode.get).isNone then
      exitCode.set (some code)
      out.close
  let proc ← BackendProcess.create 0 exitCode.get (finish 137)
  let texts ← IO.mkRef ({} : Std.TreeMap String String)
  let liveHandles ← IO.mkRef ({} : Std.TreeMap String (Std.HashSet String))
  let nextHandle ← IO.mkRef (1 : Nat)
  let sendJson (message : Json) : IO Unit := do
    let body := message.compress.toUTF8
    out.write (s!"Content-Length: {body.size}\r\n\r\n".toUTF8 ++ body)
  let send (message : JsonRpc.Message) : IO Unit := sendJson (toJson message)
  let reply (id : JsonRpc.RequestID) (method : String) (params : Json) : IO Unit := do
    if method == "initialize" then
      if backend.initializes then send (.response id (Json.mkObj [("capabilities", Json.mkObj [])]))
    else if method == "shutdown" then
      send (.response id Json.null)
    else if method == runWithMethod then
      let params ← IO.ofExcept <| fromJson? (α := Beam.LSP.RunAt.RunWithParams) params
      if ((← liveHandles.get).getD params.textDocument.uri {}).contains params.handle.value then
        send (.response id (toJson ({} : Beam.LSP.RunAt.Result)))
      else
        send (.responseError id .contentModified "unknown handle after worker restart" none)
    else if method == diagnosticsBarrierMethod then
      let params ← IO.ofExcept <| fromJson? (α := Lean.Lsp.WaitForDiagnosticsParams) params
      let text := (← texts.get).getD params.uri ""
      let fileProgress (processing : Array Json) := sendJson <| Json.mkObj [("jsonrpc", "2.0"),
        ("method", "$/lean/fileProgress"), ("params", Json.mkObj [
          ("textDocument", Json.mkObj [("uri", toJson params.uri), ("version", toJson params.version)]),
          ("processing", Json.arr processing)])]
      fileProgress #[toJson ({ range := ⟨⟨0, 0⟩, ⟨1, 0⟩⟩ } : Lean.Lsp.LeanFileProgressProcessingInfo)]
      let finish : IO Unit := do
        fileProgress #[]
        send (.response id (toJson ({
          version := params.version, hasFatalSnapshot := false,
          saveReadiness := {
            version := params.version, textHash := hash text, currentDiagnostics := backend.diagnostics }
          : DiagnosticsBarrierResult })))
      match backend.barrierHold with
      | none => finish
      -- Waits off the reader, so the backend still answers shutdown and other requests.
      | some hold => discard <| IO.mapTask (fun _ => finish) hold.result? (prio := .dedicated)
    else if method == importBasisCheckMethod then
      send (.response id (toJson ({ status := .current } : Beam.LSP.ImportBasis.CheckResult)))
    else if method == runAtMethod then
      let params ← IO.ofExcept <| fromJson? (α := Beam.LSP.RunAt.Params) params
      let handle? ← if params.storeHandle? == some true then do
          let value := s!"in-memory:{← nextHandle.modifyGet fun n => (n, n + 1)}"
          let uri := params.textDocument.uri
          liveHandles.modify fun live => live.insert uri ((live.getD uri {}).insert value)
          pure (some (⟨value⟩ : Beam.LSP.RunAt.Handle))
        else pure none
      send (.response id (toJson ({ handle? } : Beam.LSP.RunAt.Result)))
    else if backend.saves && method == saveArtifactsMethod then
      let params ← IO.ofExcept <| fromJson? (α := Beam.LSP.Save.SaveArtifactsParams) params
      for path in workerArtifactPaths params do
        if let some parent := path.parent then IO.FS.createDirAll parent
        IO.FS.writeFile path s!"in-memory-artifact:{path.fileName.getD ""}\n"
      let text := (← texts.get).getD params.textDocument.uri ""
      send (.response id (toJson (Beam.LSP.Save.SaveArtifactsCompletion.success {
        version := params.expectedVersion, textHash := hash text
      })))
    else if method != importBasisCaptureMethod then
      throw <| IO.userError s!"unexpected in-memory backend request: {method}"
  let receive (frame : String) : IO Unit := do
    let message ← BeamTest.Fixture.parseLspFrame "in-memory backend" frame
    let method ← IO.ofExcept <| message.getObjValAs? String "method"
    let params := (message.getObjVal? "params").toOption.getD Json.null
    if let .ok id := message.getObjValAs? JsonRpc.RequestID "id" then
      reply id method params
    else if method == "exit" then
      finish 0
    else if method == "textDocument/didOpen" then
      let td ← IO.ofExcept <| params.getObjVal? "textDocument"
      let uri ← IO.ofExcept <| td.getObjValAs? String "uri"
      let text ← IO.ofExcept <| td.getObjValAs? String "text"
      texts.modify (·.insert uri text.crlfToLf)
      liveHandles.modify (·.insert uri {})
    else if method == "textDocument/didChange" then
      let uri ← IO.ofExcept <| documentUri params
      let changes ← IO.ofExcept <| params.getObjValAs? (Array Json) "contentChanges"
      if let some text := changes[0]?.bind (·.getObjValAs? String "text" |>.toOption) then
        texts.modify (·.insert uri text.crlfToLf)
    else if method == "textDocument/didClose" then
      let uri ← IO.ofExcept <| documentUri params
      texts.modify (·.erase uri)
      liveHandles.modify (·.erase uri)
  let stdin : IO.FS.Stream := {
    flush := pure (), read := fun _ => pure .empty, getLine := pure "", isTty := pure false
    write := fun bytes => do
      let some frame := String.fromUTF8? bytes | throw <| IO.userError "in-memory backend: invalid UTF-8"
      receive frame
    putStr := fun frame => do
      if (← exitCode.get).isSome then throw <| IO.userError "in-memory backend has exited"
      receive frame
  }
  pure <| .ok { proc, stdin, stdout := out.reader, stderr := ← IO.FS.Handle.mk stderrPath .read }

end BeamTest.Broker
