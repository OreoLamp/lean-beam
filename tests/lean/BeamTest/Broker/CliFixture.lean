/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Cli.Commands
import Beam.Cli.ClientDoctor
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

/-- Exercise physical writes and flushes while counting every final response attempt. -/
def withFailedStdout (stream : String) (action : Beam.Cli.CliM Unit)
    (output : Beam.Cli.FailureOutput := .jsonAndDiagnostic) : IO UInt32 := do
  let stdout ← IO.getStdout
  let attempts ← IO.mkRef 0
  let failing := if stream == "stdout-fails" then
      { stdout with putStr := fun text => do
        attempts.modify (· + 1)
        stdout.putStr (text.take 12).toString
        stdout.flush
        throw <| IO.userError "fixture stdout write failed"
      }
    else
      { stdout with flush := do
        attempts.modify (· + 1)
        stdout.flush
        throw <| IO.userError "fixture stdout flush failed"
      }
  let code ← IO.withStdout failing <| Beam.Cli.run (action *> pure 0) output
  IO.eprintln s!"fixture response write attempts: {← attempts.get}"
  pure code

def clientReport (severity : String) : Beam.Cli.ClientDoctor.Report := {
  workspace := "fixture"
  clients := #[{
    client := .codex
    findings := match severity with
      | "0" => #[]
      | "1" => #[{ code := "fixture.error", status := .error, message := "fixture" }]
      | _ => #[{ code := "fixture.incomplete", status := .unknown, message := "fixture" }]
  }]
}

def main (args : List String) : IO UInt32 :=
  match args with
  | ["--session-commands", installation, root, control, generation] => do
      let command := Beam.Cli.installationSessionCommand installation root control
      IO.println <| (Json.mkObj [
        ("status", toJson (command .status)),
        ("stop", toJson (command .stop)),
        ("recover", toJson (command (.recoverGeneration generation)))
      ]).compress
      pure 0
  | "--record-invocation" :: arguments => do
      IO.println (toJson arguments).compress
      pure 0
  | ["--interrupt-watcher", mode] => InterruptWatcherTest.child mode
  | ["--blocked-output", stream, port] => do
      let some port := port.toNat?
        | throw <| IO.userError "invalid fixture port"
      unless port > 0 && port < 65536 do throw <| IO.userError "invalid fixture port"
      if stream == "stdout-fails" || stream == "stdout-flush-fails" then
        withFailedStdout stream <| blockedOutput "stdout" port.toUInt16
      else
        Beam.Cli.run <| blockedOutput stream port.toUInt16 *> pure 0
  | ["--cli-error", "owner-output", stream] =>
      withFailedStdout stream <|
        Beam.Cli.withOwnerResponse fun printReadiness => do
          try
            printReadiness <| Beam.Broker.Response.success <| Json.mkObj [("state", toJson "running")]
          finally
            -- A raw cleanup error replaces the typed writer failure, just as an
            -- owner finalizer can. The enclosing output scope must retain the guard.
            let cleanup : IO Unit := throw <| IO.userError "fixture owner cleanup failed"
            cleanup
  | ["--doctor-report-output", mode, stream] =>
      withFailedStdout stream
        (Beam.Cli.doctor "." (fun _ => pure ["fixture inspection complete"])
          { explicitRoot? := some "." } (json := mode == "json"))
        (output := if mode == "json" then .json else .text)
  | ["--client-report-output", severity, stream, format] => do
      let format ← match format with
        | "compact" => pure Beam.Cli.JsonOutputFormat.compact
        | "pretty" => pure Beam.Cli.JsonOutputFormat.pretty
        | _ => throw <| IO.userError "invalid report fixture format"
      withFailedStdout stream do
        discard <| Beam.Cli.ClientDoctor.emitReport
          (clientReport severity) { json := true } format
  | ["--cli-error", "internal"] => Beam.Cli.run do
      let action : IO Unit := throw <| IO.userError "fixture unexpected fault"
      action
      pure 0
  | ["--cli-error", "doctor-lookup", root, control] =>
      let root := System.FilePath.mk root
      let control := System.FilePath.mk control
      Beam.Cli.run do
        Beam.Cli.doctor "."
          (fun root => Beam.Cli.withProjectDaemon
            (fun _ => pure "fixture-requested-config") root (fun _ => pure []) (some control))
          { explicitRoot? := some root, explicitControlDir? := some control }
        pure 0
  | ["--cli-error", "pre-input", kind] => do
      IO.eprintln "fixture-input-ready"
      (← IO.getStderr).flush
      Beam.Cli.run do
        if kind == "text" then
          discard <| Beam.Cli.parseTextArg "run-at fixture" ["--stdin"]
        else
          discard <| Beam.Cli.parseHandleArg "-"
        throw <| Beam.Cli.CliFailure.setup "input fixture unexpectedly reached EOF"
  | ["--cli-error", "input-io", kind] => Beam.Cli.run do
      let error : IO.Error := match kind with
        | "missing" => .noFileOrDirectory "fixture-input" 2 "missing"
        | "permission" => .permissionDenied (some "fixture-input") 13 "denied"
        | "eio" => .hardwareFault 5 "fixture IO fault"
        | _ => .resourceExhausted none 24 "fixture resource exhaustion"
      throw <| Beam.Cli.CliFailure.inputFile "--text-file" "fixture-input" error
  | ["--cli-error", "broker"] => Beam.Cli.run do
      let failure : Beam.Broker.ResponseFailure := {
        error := {
          code := "fileChanged"
          message := "fixture stale file"
          data? := some (Json.mkObj [("version", toJson (7 : Nat))])
        }
        fileProgress? := some { updates := 9, done := false }
      }
      Beam.Cli.failOnError (.errorResult failure) (some "fixture-request")
      pure 0
  | ["--cli-error", "semantic"] => Beam.Cli.run do
      let response := Beam.Broker.Response.success (Json.mkObj [("success", toJson false)])
      Beam.Cli.failOnError response
      Beam.Cli.printResponse response
      pure 0
  | _ => throw <| IO.userError "unexpected CLI daemon test arguments"

end BeamTest.Broker.CliFixture

def main := BeamTest.Broker.CliFixture.main
