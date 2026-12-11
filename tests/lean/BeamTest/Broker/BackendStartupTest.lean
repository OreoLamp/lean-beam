/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.LakeEnv
import Beam.Broker.Server
import BeamTest.Fixture
import Lean

open Lean

namespace BeamTest.Broker.BackendStartupTest

open BeamTest.Fixture

private def checkWorkspaceFallbackEnv (root : System.FilePath) : IO Unit := do
  let invalidRoot := root / "invalid-workspace"
  IO.FS.createDirAll invalidRoot
  IO.FS.writeFile (invalidRoot / "lakefile.lean") "this is not a valid Lake configuration\n"
  let noConfigEnv ← Beam.Broker.computeServerEnvironment root "lean"
  let invalidConfigEnv ← Beam.Broker.computeServerEnvironment invalidRoot "lean"
  for serverEnv in #[noConfigEnv, invalidConfigEnv] do
    let some (_, some loaderPath) := serverEnv.env.find? (·.1 == Lake.sharedLibPathEnvVar)
      | throw <| IO.userError s!"expected backend environment variable {Lake.sharedLibPathEnvVar}"
    if loaderPath.isEmpty then
      throw <| IO.userError s!"expected nonempty backend environment variable {Lake.sharedLibPathEnvVar}"
  if noConfigEnv.env.any (·.1 == Lake.invalidConfigEnvVar) then
    throw <| IO.userError "plain Lean fallback unexpectedly marked Lake configuration invalid"
  unless invalidConfigEnv.env.any (·.1 == Lake.invalidConfigEnvVar) do
    throw <| IO.userError "invalid same-version Lake configuration should remain marked invalid"

private def shellQuote (value : String) : String :=
  "'" ++ value.replace "'" "'\\''" ++ "'"

private def writeExecutable (path : System.FilePath) (body : String) : IO Unit := do
  IO.FS.createDirAll (path.parent.getD ".")
  IO.FS.writeFile path body
  let rwx : IO.AccessRight := { read := true, write := true, execution := true }
  IO.setAccessRights path ⟨rwx, rwx, rwx⟩

-- The Lake helper and fake server never load a plugin. Startup still resolves its path.
private def writePluginSentinel (root : System.FilePath) : IO System.FilePath := do
  let plugin := root / "unused-plugin"
  IO.FS.writeFile plugin ""
  pure plugin

private def writeFixtureLakeHelper (root plugin : System.FilePath)
    (leanCommand? : Option System.FilePath := none) : IO System.FilePath := do
  let helper := root / "startup-helper"
  let commandArg := leanCommand?.elim "" (fun cmd => " --lean-cmd " ++ shellQuote cmd.toString)
  writeExecutable helper <| "#!/bin/sh\nexec " ++ shellQuote (← fixtureExe "beam-daemon-fixture").toString ++
    commandArg ++ " --lean-plugin " ++ shellQuote plugin.toString ++ " \"$@\"\n"
  pure helper

private def checkCompilerMismatch (root : System.FilePath) : IO Unit := do
  let sdk := root / "mismatched SDK"
  let command := sdk / "bin/lean"
  let launched := root / "unexpected-server-launch"
  writeExecutable command <| String.intercalate "\n" [
    "#!/bin/sh", "case $1 in",
    "--print-prefix) printf '%s\\n' " ++ shellQuote sdk.toString ++ ";;",
    "--githash) printf '%s\\n' " ++ shellQuote (String.ofList (List.replicate 40 '0')) ++ ";;",
    "*) printf launched > " ++ shellQuote launched.toString ++ "; exit 97;;", "esac", ""
  ]
  let plugin ← writePluginSentinel root
  let helper ← writeFixtureLakeHelper root plugin (some command)
  let response ← Beam.Broker.runLakeHelperServerEnv helper #[] { root := root.toString }
  match response with
  | .error failure =>
      unless failure.message.contains "repair or reinstall" do
        throw <| IO.userError s!"mismatch lost its repair diagnostic: {failure.message}"
  | .ok _ => throw <| IO.userError "mismatched helper returned a successful environment"
  let config := Beam.Broker.BrokerConfig.ofRuntime root {
    command := command.toString, plugin, daemonBin := helper
    toolchain := "fixture mismatch", identity := ⟨sdk, "fixture"⟩
  }
  let runtime ← Beam.Broker.ServerRuntime.create config "fixture"
  try
    let response ← runtime.dispatchRequest { Beam.Broker.Request.ensure with workspaceId? := some "fixture" }
    if response.ok then throw <| IO.userError "mismatched helper allowed backend startup"
    unless response.error?.any (fun error => error.message.contains "repair or reinstall") do
      throw <| IO.userError s!"parent lost the helper mismatch error: {(toJson response).compress}"
    if ← launched.pathExists then throw <| IO.userError "parent launched Lean despite helper mismatch"
  finally
    runtime.close

private def fakeLeanInstallProbe :=
  "if [ \"${1:-}\" = \"--print-prefix\" ]; then exec lean --print-prefix; fi"

private def writeResponseErrorServer (root : System.FilePath) : IO System.FilePath := do
  let script := root / "fake-lean-startup-response-error.sh"
  let body := String.intercalate "\n" [
    "#!/usr/bin/env bash",
    "set -euo pipefail",
    fakeLeanInstallProbe,
    "printf '%s\\n' \"$$\" > \"$(dirname \"$0\")/fake-lean.pid\"",
    "frame() {",
    "  local body=\"$1\"",
    "  printf 'Content-Length: %s\\r\\n\\r\\n%s' \"${#body}\" \"$body\"",
    "}",
    "notif='{\"jsonrpc\":\"2.0\",\"method\":\"window/logMessage\",\"params\":{\"type\":4,\"message\":\"early startup message\"}}'",
    "err='{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32603,\"message\":\"initialize failed\"}}'",
    "frame \"$notif\"",
    "frame \"$err\"",
    "exec sleep 5"
  ] ++ "\n"
  writeExecutable script body
  pure script

private partial def waitForProcessGone (pid : Nat) (tries : Nat := 80) : IO Unit := do
  if !(← BeamTest.Fixture.processExists pid.toUInt32) then
    pure ()
  else if tries == 0 then
    throw <| IO.userError s!"failed provisional backend process {pid} remained alive"
  else
    IO.sleep 25
    waitForProcessGone pid (tries - 1)

private def writeAbruptExitServer (root : System.FilePath) : IO System.FilePath := do
  let script := root / "fake-lean-startup-abrupt-exit.sh"
  let stderr := "stderr-prefix-start\n" ++ String.ofList (List.replicate 10000 'é') ++ "\nAstderr-tail-marker\n"
  let body := String.intercalate "\n" [
    "#!/usr/bin/env bash",
    "set -euo pipefail",
    fakeLeanInstallProbe,
    shellQuote (← BeamTest.Fixture.Program.peer).path.toString ++ " err " ++ shellQuote stderr,
    "exit 23"
  ] ++ "\n"
  writeExecutable script body
  pure script

private def checkStartupFailure
    (root fakeServer : System.FilePath)
    (expected : String)
    (checkPidGone := false)
    (forbidden? : Option String := none)
    (maxMessageLength? : Option Nat := none) : IO Unit := do
  let plugin ← writePluginSentinel root
  let helper ← writeFixtureLakeHelper root plugin
  let config := Beam.Broker.BrokerConfig.ofRuntime root {
    command := fakeServer.toString
    plugin
    daemonBin := helper
    toolchain := "startup fixture"
    identity := ⟨root, "startup fixture"⟩
  }
  let runtime ← Beam.Broker.ServerRuntime.create config "startup-fixture" (backend := { shutdownTimeoutMs := 50 })
  try
    let resp ← runtime.dispatchRequest
      { Beam.Broker.Request.ensure with workspaceId? := some "startup-fixture" }
    if resp.ok then
      throw <| IO.userError s!"expected backend startup failure, got success {(toJson resp).compress}"
    let some err := resp.error?
      | throw <| IO.userError s!"expected backend startup error payload, got {(toJson resp).compress}"
    if err.code != "internalError" then
      throw <| IO.userError s!"expected internalError for startup failure, got {(toJson resp).compress}"
    unless err.message.contains "Lean backend failed during startup" do
      throw <| IO.userError s!"expected startup failure phase, got {(toJson resp).compress}"
    unless err.message.contains "backend stderr tail (last 16384 bytes):" do
      throw <| IO.userError s!"expected bounded stderr label, got {(toJson resp).compress}"
    unless err.message.contains expected do
      throw <| IO.userError s!"expected startup failure to mention '{expected}', got {(toJson resp).compress}"
    if let some forbidden := forbidden? then
      if err.message.contains forbidden then
        throw <| IO.userError s!"expected bounded startup failure to omit '{forbidden}', got {(toJson resp).compress}"
    if let some maxMessageLength := maxMessageLength? then
      if err.message.length > maxMessageLength then
        throw <| IO.userError
          s!"expected startup failure at most {maxMessageLength} characters, got {err.message.length}"
    if checkPidGone then
      let pidText ← IO.FS.readFile (root / "fake-lean.pid")
      let some pid := pidText.trimAscii.toString.toNat?
        | throw <| IO.userError s!"invalid fake backend pid '{pidText}'"
      runtime.close
      waitForProcessGone pid
  finally
    runtime.close

/-- Each runtime's child environment reaches the Lake helper and the Lean server it starts, and only
theirs: the engine's own environment carries none of it, and a runtime without it starts children
without it. The helper's receipt is the real fixture helper's gate, released before it starts. -/
private def checkChildEnvironment (root : System.FilePath) : IO Unit := do
  let gate := root / "gate"
  IO.FS.createDirAll gate
  IO.FS.writeFile (gate / "enabled") ""
  IO.FS.writeFile (gate / "release") ""
  let observed := root / "server-observed"
  let server := root / "fake-lean-child-env.sh"
  writeExecutable server <| String.intercalate "\n" [
    "#!/bin/sh", fakeLeanInstallProbe,
    "printf '%s' \"${BEAM_TEST_SAVE_GATE_OP-unset}\" > " ++ shellQuote observed.toString, "exit 23", ""]
  let plugin ← writePluginSentinel root
  let helper ← writeFixtureLakeHelper root plugin
  if (← IO.getEnv "BEAM_TEST_SAVE_GATE_DIR").isSome then
    throw <| IO.userError "the engine itself carries the child gate; the case would prove nothing"
  for childEnv in #[#[("BEAM_TEST_SAVE_GATE_DIR", some gate.toString),
      ("BEAM_TEST_SAVE_GATE_OP", some "server-env")], #[]] do
    let configured := !childEnv.isEmpty
    let config := Beam.Broker.BrokerConfig.ofRuntime root {
      command := server.toString, plugin, daemonBin := helper, childEnv
      toolchain := "child environment fixture", identity := ⟨root, "child environment fixture"⟩
    }
    let runtime ← Beam.Broker.ServerRuntime.create config "child-env" (backend := { shutdownTimeoutMs := 50 })
    try
      let response ← runtime.dispatchRequest
        { Beam.Broker.Request.ensure with workspaceId? := some "child-env" }
      if response.ok then throw <| IO.userError "the fake server unexpectedly started"
      if (← (gate / "entered").pathExists) != configured then
        throw <| IO.userError s!"helper gate receipt with child environment {configured}: wrong"
      let expected := if configured then "server-env" else "unset"
      let seen ← IO.FS.readFile observed
      if seen != expected then
        throw <| IO.userError s!"server saw gate operation '{seen}', expected '{expected}'"
    finally
      runtime.close
    if configured then IO.FS.removeFile (gate / "entered")

@[beam_case inprocess "broker.startup.workspace-fallback-environment"]
def workspaceFallbackEnvironment : IO Unit := withScratchDir checkWorkspaceFallbackEnv

@[beam_case process "broker.startup.compiler-mismatch" on posix]
def compilerMismatch : IO Unit := withScratchDir fun root => do
  checkCompilerMismatch root

@[beam_case process "broker.startup.startup-response-failure" on posix]
def startupResponseFailure : IO Unit := withScratchDir fun root => do
  let responseErrorServer ← writeResponseErrorServer root
  checkStartupFailure root responseErrorServer "initialize failed" (checkPidGone := true)

@[beam_case process "broker.startup.child-environment" on posix]
def childEnvironment : IO Unit := withScratchDir checkChildEnvironment

@[beam_case process "broker.startup.startup-abrupt-exit" on posix]
def startupAbruptExit : IO Unit := withScratchDir fun root => do
  let abruptExitServer ← writeAbruptExitServer root
  checkStartupFailure root abruptExitServer "stderr-tail-marker"
    (forbidden? := some "stderr-prefix-start") (maxMessageLength? := some 17000)

end BeamTest.Broker.BackendStartupTest
