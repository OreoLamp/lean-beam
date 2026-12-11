/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Broker.Server
import Beam.Broker.LakeHelperMain
import Beam.WorkspaceOutput
import BeamTest.Broker.SaveOwnerTest
import BeamTest.Fixture
import Beam.Task

private structure Fixture where
  command : String := "lean"
  plugin? : Option System.FilePath := none
  configHash : String := "fixture"
  boundPortFile? : Option System.FilePath := none
  initialRequestTimeoutMs : Nat := Beam.Broker.daemonInitialRequestTimeoutMs
  /-- `--child-env NAME=VALUE`: the runtime's own child configuration, never inherited. -/
  childEnv : Array (String × Option String) := #[]
  args : List String := []

private def extract (fixture : Fixture) : List String → Except String Fixture
  | [] => pure fixture
  | "--lean-cmd" :: command :: rest => extract { fixture with command } rest
  | "--lean-plugin" :: plugin :: rest => extract { fixture with plugin? := some plugin } rest
  | "--bound-port-file" :: path :: rest =>
      extract { fixture with boundPortFile? := some (System.FilePath.mk path) } rest
  | "--initial-request-timeout-ms" :: raw :: rest => do
      let some ms := raw.toNat?
        | throw s!"invalid --initial-request-timeout-ms '{raw}'"
      extract { fixture with initialRequestTimeoutMs := ms } rest
  | "--child-env" :: entry :: rest =>
      match entry.splitOn "=" with
      | name :: value@(_ :: _) =>
          extract { fixture with childEnv := fixture.childEnv.push (name, some ("=".intercalate value)) } rest
      | _ => throw s!"invalid --child-env '{entry}', expected NAME=VALUE"
  | "--config-hash" :: value :: rest =>
      extract { fixture with configHash := value, args := fixture.args ++ ["--config-hash", value] } rest
  | arg :: rest => extract { fixture with args := fixture.args ++ [arg] } rest

/-- Gate real helper work after its ownership handshake; this executable is never shipped. The
helper is a runtime's child, so it reads the gate from the child environment that runtime set. -/
private def gateHelper (args : List String) : IO Unit := do
  let [operation, directory] := args | return
  let some gateDirectory ← IO.getEnv "BEAM_TEST_SAVE_GATE_DIR" | return
  let gateDirectory := System.FilePath.mk gateDirectory
  unless ← (gateDirectory / "enabled").pathExists do return
  unless (← IO.getEnv "BEAM_TEST_SAVE_GATE_OP") == some operation do return
  let ready := Lean.Json.mkObj [
    ("job", Lean.toJson directory)
  ]
  IO.FS.writeFile (gateDirectory / "entered.tmp") ready.compress
  IO.FS.rename (gateDirectory / "entered.tmp") (gateDirectory / "entered")
  let deadline := (← IO.monoMsNow) + 25000
  repeat
    if ← (gateDirectory / "fail").pathExists then
      throw <| IO.userError "controlled save helper failure"
    if ← (gateDirectory / "release").pathExists then return
    if (← IO.monoMsNow) >= deadline then
      throw <| IO.userError "save-finalization helper gate timed out"
    IO.sleep 10

/-- Owned output producer for workspace output capture: short unterminated fragments on both
streams, a stdin release gate, then output beyond pipe capacity and the pending budget, ending in
malformed UTF-8. `flood` keeps emitting after release until the parent revokes output. -/
private def produceOutput (flood : Bool) : IO Unit := do
  let stdout ← IO.getStdout
  let stderr ← IO.getStderr
  stdout.putStr "α"
  stdout.flush
  stderr.putStr "warning"
  stderr.flush
  unless (← (← IO.getStdin).getLine) == "release\n" do
    throw <| IO.userError "output producer was not released"
  let fragment := String.ofList (List.replicate Beam.WorkspaceOutput.chunkLimit 'x')
  while flood do
    stdout.putStr fragment
    stdout.flush
  -- The parent stops consuming while this exceeds both pipe capacity and its pending budget.
  stdout.putStr (String.ofList (List.replicate (2 * Beam.WorkspaceOutput.byteLimit) 'x'))
  -- Exercise malformed and incomplete UTF-8 independently of typed result transport.
  stdout.write (ByteArray.mk #[255, 226])
  stdout.flush

/-- Fast stub prepare-save for synthetic-reply owner cases that never invoke a real Lean worker. -/
private def runFakePrepareSave (directory : System.FilePath) : IO Unit := do
  let stdin ← IO.getStdin
  unless (← stdin.getLine).trimAscii == "go" do Beam.ProcessJob.parentLost
  let owner ← Beam.dedicatedTask do
    try discard <| stdin.readToEnd finally Beam.ProcessJob.parentLost
  let response : Except Beam.Broker.BrokerFailure Lean.Json ← try
    Beam.requirePrivateDir "target Lake helper job directory" directory
      (← Beam.observePrivateDir directory)
    let json ← Beam.Broker.LakeHelperJob.readJson (Beam.Broker.LakeHelperJob.requestPath directory)
    let request : Beam.Broker.LakeHelperSaveRequest ← IO.ofExcept <| Lean.fromJson? json
    let root := System.FilePath.mk request.root
    let libDir := root / ".lake" / "build" / "lib" / "lean"
    let irDir := root / ".lake" / "build" / "ir"
    let spec : Beam.Broker.LeanSaveSpec := {
      moduleName := "Main"
      oleanPath := libDir / "Main.olean"
      ileanPath := libDir / "Main.ilean"
      cPath := irDir / "Main.c"
      tracePath := libDir / "Main.trace"
      traceMetadata := Lean.toJson (Lake.BuildMetadata.ofStub (Lake.Hash.ofNat 0))
    }
    pure <| .ok (Lean.toJson spec)
  catch error => pure <| .error {
    code := .internalError, message := error.toString
  }
  Beam.Broker.LakeHelperJob.publish directory response
  discard <| IO.wait owner

/-- Explicit component fixtures are confined to this non-shipped test executable. -/
def main (args : List String) : IO Unit := do
  -- Output producers need neither a runtime description nor the checkout's plugin.
  match args with
  | ["workspace-output-producer"] => return ← produceOutput false
  | ["workspace-output-flood"] => return ← produceOutput true
  | _ => pure ()
  let fixture ← IO.ofExcept <| (extract {} args).mapError IO.userError
  let plugin ← fixture.plugin?.mapM Beam.resolveExistingPath
  let plugin ← match plugin with
    | some plugin => pure plugin
    | none => BeamTest.Fixture.pluginPath
  let description : Beam.Runtime.Description := {
    command := fixture.command, plugin, daemonBin := ← IO.appPath
    toolchain := "library fixture", identity := ⟨(← IO.currentDir), "library fixture"⟩
    childEnv := fixture.childEnv
  }
  match fixture.args with
  | ["save-owner-test", case, root, gate] =>
      BeamTest.Broker.SaveOwnerTest.run description (← Beam.resolveExistingPath root) case gate
  | "lake-helper" :: helperArgs =>
      if (← IO.getEnv "BEAM_TEST_FAKE_PREPARE_SAVE") == some "1" then
        if let ["prepare-save", directory] := helperArgs then
          runFakePrepareSave (System.FilePath.mk directory)
          return
      Beam.Broker.LakeHelperMain.main (do
        gateHelper helperArgs
        pure fun _ => pure description) helperArgs
  | _ =>
      Beam.Broker.runDaemon (fun root =>
        pure (Beam.Broker.BrokerConfig.ofRuntime root description, fixture.configHash)) fixture.args
        (fun endpoint => do
          if let some path := fixture.boundPortFile? then
            let .tcp port := endpoint
            let pending := path.addExtension "tmp"
            IO.FS.writeFile pending (toString port)
            IO.FS.rename pending path)
        fixture.initialRequestTimeoutMs
