/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Broker.Server
import BeamTest.Broker.DocumentFixture

/-!
The transcript peer owns one LSP exchange. The fixture owns its process and both pipe readers
until they settle, including when a broker assertion fails.
-/

open Lean
open Beam.Broker

namespace BeamTest.Broker.StreamDedupTest

private def fixtureWorkspaceId : WorkspaceId :=
  "stream-dedup-fixture"

private def sourceName : String := "Tracked.lean"

private def diagnostic (start finish : Lsp.Position) (severity : Nat) (message : String) : Json :=
  Json.mkObj [
    ("range", toJson ({ start, «end» := finish } : Lsp.Range)),
    ("severity", toJson severity),
    ("message", toJson message)
  ]

private def publishDiagnostics (uri : String) (diagnostics : Array Json) : Json :=
  Json.mkObj [
    ("jsonrpc", toJson ("2.0" : String)),
    ("method", toJson ("textDocument/publishDiagnostics" : String)),
    ("params", Json.mkObj [("uri", toJson uri), ("version", toJson (1 : Nat)),
      ("diagnostics", Json.arr diagnostics)])
  ]

private def oneRequestTranscriptPython : String := r#"
import json
import os
import sys

transcript, method = sys.argv[1:]
request_input = sys.stdin.buffer

# This peer expects the one Content-Length header emitted by Lean's LSP writer.
name, sep, length = request_input.readline().partition(b':')
if name != b'Content-Length' or not sep or request_input.readline() != b'\r\n':
    sys.exit('fixture peer: missing Content-Length header or separator')
size = int(length)
if size <= 0:
    sys.exit('fixture peer: empty LSP request body')
body = request_input.read(size)
if len(body) != size:
    sys.exit('fixture peer: incomplete LSP request body')
request = json.loads(body)
if request.get('method') != method or type(request.get('id')) is not int or request['id'] != 1:
    sys.exit(f'fixture peer: expected {method} with ID 1, got {request!r}')

try:
    with open(transcript, 'rb') as messages:
        sys.stdout.buffer.write(messages.read())
    sys.stdout.buffer.flush()
except BrokenPipeError:
    os._exit(0)

# Both a release byte and EOF (including runner abort) end the peer's lifetime.
if request_input.read(1) not in (b'!', b''):
    sys.exit('fixture peer: unexpected release byte')
os._exit(0)
"#

private def settlementTimeoutMs : Nat := 3000

private def terminationIssues (proc : BackendProcess) : IO (Array String) := do
  match ← proc.terminate settlementTimeoutMs with
  | .exited 0 => pure #[]
  | .exited code => pure #[s!"fixture peer exited with status {code} during cleanup"]
  | .unconfirmed waitError? signalError? =>
      let wait := (waitError?.map IO.Error.toString).getD "no exit observed"
      let signal := (signalError?.map IO.Error.toString).getD "no signal error"
      pure #[s!"fixture peer exit unconfirmed (wait: {wait}, signal: {signal})"]

private def releasePeer (session : Session) : IO Unit := do
  -- The reader holds a session reference, so dropping the caller's stdin would not send EOF.
  session.stdin.putStr "!"
  session.stdin.flush
  match ← session.proc.waitForExit settlementTimeoutMs with
  | some (.exited 0) => pure ()
  | some (.exited code) => throw <| IO.userError s!"fixture peer exited with status {code}"
  | some (.waitFailed err) => throw <| IO.userError s!"fixture peer wait failed: {err}"
  | none => throw <| IO.userError "fixture peer did not exit after release"

private def awaitReaders
    (reader : Task (Except IO.Error Unit)) (capture : Beam.StderrCapture) : IO (Array String) := do
  let stdoutIssues ← match ← Beam.waitTaskWithTimeout reader settlementTimeoutMs with
    | some (.ok ()) => pure #[]
    | some (.error err) => pure #[s!"fixture stdout reader failed: {err}"]
    | none => pure #["fixture stdout reader did not finish"]
  let stderrIssues ← match ← capture.awaitCompletion settlementTimeoutMs with
    | .drained => pure #[]
    | .sourceFailed err => pure #[s!"fixture stderr drain failed: {err}"]
    | .pipeStillOpen => pure #["fixture stderr pipe remained open"]
  pure (stdoutIssues ++ stderrIssues)

private def finishFixture (outcome : Except IO.Error Unit) (issues : Array String) : IO Unit := do
  if issues.isEmpty then
    IO.ofExcept outcome
  else
    let failures := match outcome with
      | .ok () => issues
      | .error err => #[err.toString] ++ issues
    throw <| IO.userError (String.intercalate "\n" failures.toList)

private def withScratch (check : System.FilePath → IO Unit) : IO Unit := do
  let allocated ← IO.FS.createTempDir
  let outcome ← (do check (← IO.FS.realPath allocated)).toBaseIO
  let issues ← match ← (IO.FS.removeDirAll allocated).toBaseIO with
    | .ok () => pure #[]
    | .error err => pure #[s!"fixture scratch cleanup failed at {allocated}: {err}"]
  finishFixture outcome issues

private def withPeer
    (root : System.FilePath) (method : String) (publications : Array Json)
    (result : Json) (docs : Std.TreeMap String DocState)
    (check : Session → IO Unit) : IO Unit := do
  let transcript := root / "worker transcript.lsp"
  IO.FS.withFile transcript .write fun handle => do
    let stream := IO.FS.Stream.ofHandle handle
    for message in publications do
      stream.writeSerializedLspMessage message.compress
    stream.writeLspResponse ({ id := 1, result } : JsonRpc.Response Json)
  let child ← IO.Process.spawn {
    toStdioConfig := brokerStdio
    cmd := "python3"
    args := #["-E", "-S", "-c", oneRequestTranscriptPython, transcript.toString, method]
    cwd := root.toString
  }
  let proc ← BackendProcess.create child.pid child.tryWait child.kill
  let capture ← match ← (startBackendStderrCapture child.stderr).toBaseIO with
    | .ok capture => pure capture
    | .error err =>
        finishFixture (.error err) (← terminationIssues proc)
        return
  let session : Session := {
    workspaceId := fixtureWorkspaceId
    workspaceGeneration := 1
    root
    epoch := 1
    sessionToken := "fake-stream-session"
    proc
    stdin := IO.FS.Stream.ofHandle child.stdin
    stdout := IO.FS.Stream.ofHandle child.stdout
    stderrCapture := capture
    pending := ← PendingRequestStore.create
    docs
  }
  let reader ← IO.asTask (prio := .dedicated) <| sessionReaderLoop session
  let outcome ← (do
    check session
    releasePeer session).toBaseIO
  let peerIssues ← if outcome.isOk then pure #[] else terminationIssues proc
  let issues := peerIssues ++ (← awaitReaders reader capture)
  let stderr ← if outcome.isOk && issues.isEmpty then pure "" else capture.snapshot
  finishFixture outcome (if stderr.isEmpty then issues else issues.push s!"fixture peer stderr:\n{stderr}")

private def serverWithSession (session : Session) : IO ServerRuntime := do
  let server ← ServerRuntime.create { root := session.root } session.workspaceId
  server.state.atomically do
    let state ← get
    let some workspace := state.workspaces.get? session.workspaceId
      | throw <| IO.userError "fixture server did not create its initial workspace"
    let workspace := { workspace with lean := { workspace.lean with session? := some session } }
    set { state with workspaces := state.workspaces.insert session.workspaceId workspace }
  pure server

def trackedDiagnostics : IO Unit := withScratch fun root => do
  let uri := sessionUri (root / sourceName)
  let method := "textDocument/waitForDiagnostics"
  -- A first-seen warning is later in the file and reappears after a different snapshot.
  let a := diagnostic ⟨2, 0⟩ ⟨2, 4⟩ 2 "first warning"
  let b := diagnostic ⟨1, 2⟩ ⟨1, 6⟩ 2 "second warning"
  let publications := #[#[a], #[a], #[b], #[a, b], #[b]].map (publishDiagnostics uri)
  withPeer root method publications (Json.mkObj []) {} fun session => do
    let streamed ← IO.mkRef #[]
    let result ← sendRequestJsonTrackedDetailed session method
      (toJson <| Lsp.WaitForDiagnosticsParams.mk uri 1)
      (tracked := some (uri, 1)) (diagnosticScope := .all)
      (emitDiagnostic? := some fun event => streamed.modify (·.push event))
    let (_, _, _, diagnostics) ← match result with
      | .ok reply => pure reply
      | .error failure =>
          throw <| IO.userError s!"expected tracked request success, got {(toJson failure.toResponse).compress}"
    let events ← streamed.get
    unless events.map (fun event => (event.path, event.message)) ==
        #[("Tracked.lean", "first warning"), ("Tracked.lean", "second warning")] do
      throw <| IO.userError s!"expected relative paths and first-seen stream, got {(toJson events).compress}"
    unless diagnostics.map (·.message) == #["second warning"] do
      throw <| IO.userError s!"expected only the latest diagnostic snapshot, got {(toJson diagnostics).compress}"

def runAtSetup : IO Unit := withScratch fun root => do
  let path := root / sourceName
  let text := "def tracked : Nat := 1\n"
  IO.FS.writeFile path text
  let uri := sessionUri path
  let snapshot := DocumentState.FileSnapshot.ofText text (← Lake.getFileMTime path) (readSeq := 1)
  let doc ← DocumentFixture.accepted snapshot
  let setupProgress := diagnostic ⟨0, 0⟩ ⟨1, 0⟩ 3 "✔ [1/2] Built Tracked (1s)\n"
  let ordinaryError := diagnostic ⟨2, 0⟩ ⟨2, 6⟩ 1 "regular file error"
  let publications := #[publishDiagnostics uri #[setupProgress, ordinaryError]]
  let result := Json.mkObj [("success", toJson true)]
  let docs := ({} : Std.TreeMap String DocState).insert uri doc
  withPeer root "$/lean/runAt" publications result docs fun session => do
    let server ← serverWithSession session
    let streamed ← IO.mkRef #[]
    let resp ← server.dispatchRequest {
      payload := .runAt {
        path := sourceName
        version? := some 1
        line := 0
        character := 2
        text := "#check tracked"
      }
      workspaceId? := some fixtureWorkspaceId
    } (emitDiagnostic? := some fun event => streamed.modify (·.push event))
    unless resp.ok do
      throw <| IO.userError s!"expected run_at success, got {(toJson resp).compress}"
    let events ← streamed.get
    unless events.map (fun event => (event.path, event.severity?, event.message)) ==
        #[("Tracked.lean", some .information, "✔ [1/2] Built Tracked (1s)\n")] do
      throw <| IO.userError s!"expected only relative informational setup progress, got {(toJson events).compress}"

end BeamTest.Broker.StreamDedupTest
