/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Assert
import BeamTest.TestHarness

/-! The LSP cases' server bracket, against a scripted peer standing in for `lean --server`. -/

namespace BeamTest.TestHarnessTest

open BeamTest.Assert BeamTest.Fixture

private def frame (body : String) : String :=
  s!"Content-Length: {body.utf8ByteSize}\r\n\r\n{body}"

/-- An ordinary shutdown requires exit status 0: a server that answers `shutdown`, reads `exit`
and then exits 23 fails the case. A server the case returns without shutting down is killed and
reported. -/
@[beam_case inprocess "lsp.harness.shutdown-status"]
def shutdownStatus : IO Unit := withScratchDir fun dir => do
  let peer ← Program.peer
  let start (steps : Array String) := spawn peer steps (stdio := Lean.Lsp.Ipc.ipcStdioConfig)
  let (shutdown, exit) := (dir / "shutdown.json", dir / "exit.json")
  let server ← start #["lsp-read", shutdown.toString, "out", frame "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":null}",
    "lsp-read", exit.toString, "exit", "23"]
  requireFailure "a nonzero exit after shutdown" "the server exited 23 after an ordinary shutdown"
    (TestHarness.withServer server (TestHarness.shutdownServer 7))
  require "the peer received shutdown, then exit"
    ((← IO.FS.readFile shutdown).contains "\"shutdown\"" && (← IO.FS.readFile exit).contains "\"exit\"")
  requireFailure "a server left running" "the case returned without shutting the server down; it was killed"
    (TestHarness.withServer (← start #["hang"]) (pure ()))

end BeamTest.TestHarnessTest
