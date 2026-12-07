/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Broker.LakeHelper
import BeamTest.Broker.SaveTraceFixture

open Lean Beam.Broker

private def runHelper (args : List String) : IO Unit := do
  let helper :: operation :: options := args
    | throw <| IO.userError "expected HELPER OPERATION [CANCEL-FILE]"
  let some operation := LakeHelperOperation.ofString? operation
    | throw <| IO.userError "invalid fixture operation"
  let request ← IO.ofExcept <| Json.parse (← (← IO.getStdin).readToEnd)
  let cancelled ← IO.mkRef false
  let output ← Beam.WorkspaceOutput.Buffer.create
  let some publisher ← output.borrow
    | throw <| IO.userError "new fixture output buffer was closed"
  let done ← IO.mkRef false
  let watcher? ← options.head?.mapM fun path =>
    IO.asTask (prio := Task.Priority.dedicated) do
      repeat
        if ← done.get then break
        if ← (System.FilePath.mk path).pathExists then
          cancelled.set true
          break
        IO.sleep 10
  let result : Except BrokerFailure Json ← try
    LakeHelperJob.runRequest helper operation request {
      cancelRef? := some cancelled, output? := some publisher }
  finally
    done.set true
    if let some watcher := watcher? then discard <| IO.wait watcher
  output.seal
  -- This fixture retains the bounded tail until completion; live pipe delivery is
  -- checked by the gated producer in the existing CLI daemon test executable.
  let stderr ← IO.getStderr
  while true do
    match ← output.poll with
    | .chunk chunk => stderr.putStr chunk.text
    | .closed => break
    | .waiting _ => throw <| IO.userError "sealed fixture output was still waiting"
  stderr.flush
  let response := match result with
    | .ok value => Response.success value
    | .error failure => failure.toResponse
  IO.println (toJson response).compress

/-- Exercise a real post-response temporary-directory cleanup failure without a production hook. -/
private def cleanupFaultHelper (directory : System.FilePath) : IO Unit := do
  let stdin ← IO.getStdin
  unless (← stdin.getLine).trimAscii == "go" do
    throw <| IO.userError "fixture helper expected assignment before project code"
  let owner ← IO.asTask (prio := Task.Priority.dedicated) do
    try discard <| stdin.readToEnd finally Beam.ProcessJob.parentLost
  let request ← LakeHelperJob.readJson (LakeHelperJob.requestPath directory)
  let response ← IO.ofExcept <| LakeHelperResponse.decode (α := Json) (← IO.ofExcept <| request.getObjVal? "response")
  let marker ← IO.ofExcept <| request.getObjValAs? System.FilePath "marker"
  let receipt ← IO.ofExcept <| request.getObjValAs? System.FilePath "receipt"
  let obstacle := directory / "cleanup-denied"
  IO.FS.createDir obstacle
  IO.FS.writeFile (obstacle / "owned") "fixture-owned cleanup obstacle\n"
  IO.FS.writeFile receipt (Json.mkObj [
    ("directory", toJson obstacle), ("pid", toJson (← IO.Process.getPID).toNat)]).compress
  IO.setAccessRights obstacle {}
  IO.FS.writeFile marker "operation finished\n"
  LakeHelperJob.publish directory response
  -- The real client owns termination and reaping, including owner-loss handling.
  discard <| IO.wait owner

/-- Non-shipped client for exercising owned helper messages and retained-child cleanup. -/
def main (args : List String) : IO Unit := do
  match args with
  | ["save-trace-fixture", root] =>
      BeamTest.Broker.SaveTraceFixture.write (System.FilePath.mk root)
  | ["write-prepared-trace", root] =>
      BeamTest.Broker.SaveTraceFixture.writePrepared (System.FilePath.mk root)
  | ["lake-helper", "server-env", directory] => cleanupFaultHelper directory
  | ["--process-job-exit"] => do
      unless (← (← IO.getStdin).getLine).trimAscii == "exit" do
        throw <| IO.userError "fixture expected exit permission after job assignment"
  | _ => runHelper args
