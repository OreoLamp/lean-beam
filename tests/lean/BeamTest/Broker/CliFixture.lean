/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Cli.Commands
import BeamTest.Broker.InterruptWatcherTest

open Lean

namespace BeamTest.Broker.CliFixture

private def projectDaemonClientForTest
    (endpoint : Beam.Broker.Transport.Endpoint)
    (controlDir : System.FilePath) : Beam.Cli.ProjectDaemonClient := {
  endpoint
  identity := { daemonId := "test-generation", configHash := "test-config" }
  capability := "test-capability"
  workspaceId := Beam.Cli.projectDaemonWorkspaceId
  controlDir
}

private def withFirstStderrWrite (before : IO Unit) (action : IO α) : IO α := do
  let stderr ← IO.getStderr
  let first ← IO.mkRef true
  let observed := { stderr with putStr := fun text => do
    if ← first.get then
      first.set false
      before
    stderr.putStr text
  }
  IO.withStderr observed action

/-- Run the real CLI request/rendering path against a parent-owned fake broker. -/
private def blockedOutputRequest : Beam.Broker.Request := {
  payload := .saveOlean { path := "Main.lean" }
}

def blockedOutput (stream : String) (port : UInt16) : Beam.Cli.CliM Unit := do
  let root : System.FilePath := "/tmp"
  let client := projectDaemonClientForTest (.tcp port) root
  match stream with
  | "progress-start" =>
      ExceptT.mk <| withFirstStderrWrite (do
        IO.println "progress start reached"
        (← IO.getStdout).flush
        -- The parent sends SIGINT before releasing the first progress write.
        unless (← (← IO.getStdin).getLine) == "release\n" do
          throw <| IO.userError "progress start gate was not released") <|
        (Beam.Cli.callBrokerWithProgress root client blockedOutputRequest
          (Beam.Cli.syncWaitSpec "Main.lean")).run
  | "stderr" =>
      ExceptT.mk <| withFirstStderrWrite (do
        IO.println "diagnostic write reached"
        (← IO.getStdout).flush) <|
        (Beam.Cli.callBrokerWithProgress root client blockedOutputRequest
          (Beam.Cli.syncWaitSpec "Main.lean")).run
  | "stderr-fails" | "stderr-fails-once" | "stderr-flush-fails" =>
      let stderr ← IO.getStderr
      let first ← IO.mkRef true
      let fail : IO Unit := do
        if ← first.get then
          first.set false
          IO.println "fixture stderr failed"
          (← IO.getStdout).flush
        throw <| IO.userError "fixture stderr write or flush failed"
      let failing := if stream == "stderr-flush-fails" then
          { stderr with flush := fail }
        else
          { stderr with putStr := fun text => do
            -- Progress tests must fail on the broker event, after the request
            -- was sent, rather than on the locally queued start notice.
            if text.contains "fixture progress start" then return
            if (← first.get) || stream == "stderr-fails" then fail
            else stderr.putStr text
          }
      let spec := { Beam.Cli.syncWaitSpec "Main.lean" with startMsg := "fixture progress start" }
      ExceptT.mk <| IO.withStderr failing <|
        (Beam.Cli.callBrokerWithProgress root client blockedOutputRequest spec).run
  | "stdout" => Beam.Cli.callBroker root client blockedOutputRequest
  | "stdout-progress" =>
      Beam.Cli.callBrokerWithProgress root client blockedOutputRequest
        (Beam.Cli.syncWaitSpec "Main.lean")
  | _ => throw <| Beam.Cli.CliFailure.usage s!"unknown blocked output stream: {stream}"

def main (args : List String) : IO UInt32 := BeamTest.Fixture.withTemporaryScratchRoot do
  match args with
  | ["--interrupt-watcher", mode] => InterruptWatcherTest.child mode
  | ["--blocked-output", stream, port] => do
      let some port := port.toNat?
        | throw <| IO.userError "invalid fixture port"
      unless port > 0 && port < 65536 do throw <| IO.userError "invalid fixture port"
      Beam.Cli.run <| blockedOutput stream port.toUInt16 *> pure 0
  | ["--cli-error", "pre-input", kind] => do
      IO.eprintln "fixture-input-ready"
      (← IO.getStderr).flush
      Beam.Cli.run do
        if kind == "text" then
          discard <| Beam.Cli.parseTextArg "run-at fixture" ["--stdin"]
        else
          discard <| Beam.Cli.parseHandleArg "-"
        throw <| Beam.Cli.CliFailure.setup "input fixture unexpectedly reached EOF"
  | _ => throw <| IO.userError "unexpected CLI daemon test arguments"

end BeamTest.Broker.CliFixture

def main := BeamTest.Broker.CliFixture.main
