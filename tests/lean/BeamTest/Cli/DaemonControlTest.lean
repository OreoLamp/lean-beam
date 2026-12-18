/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Broker.Config
import BeamTest.Cli.Support

/-! CLI daemon control: session decisions, descriptors, registry reads, incidents, doctor and locks. -/

open Lean
open BeamTest.Assert (failureMessage require requireFailure requireJsonNull requireJsonString requireFieldAbsent)
open BeamTest.Fixture (symlink snapshot withScratchDir)
open BeamTest.Cli.Support

namespace BeamTest.Cli.DaemonControlTest

@[beam_case pure "cli.daemon-control.config-lowering"]
private def checkLeanConfigLowering : Except String Unit := do
  let root := System.FilePath.mk "/beam-fixture/backend-config-project"
  let daemonBin := System.FilePath.mk "/bundle/bin/beam-daemon"
  let lean : Beam.Runtime.Description := {
    command := "/toolchain/bin/lean"
    plugin := "/bundle/lib/libbeam_LSP.so"
    toolchain := "leanprover/lean4:v4.34.0"
    identity := ⟨"/bundle", "lean-bundle"⟩
    daemonBin
  }
  let leanOnly :=
    Beam.Cli.RuntimeDescription.toWorkspaceBinding lean
      Beam.Cli.projectDaemonWorkspaceId root
  BeamTest.Assert.Pure.require "Lean-only lowering should retain the complete Lean command"
    (leanOnly.leanCmd == lean.command)
  BeamTest.Assert.Pure.require "Lean-only lowering should retain the complete Lean plugin"
    (leanOnly.plugin == lean.plugin.toString)
  BeamTest.Assert.Pure.require "Lean-only lowering should retain the complete Lean toolchain"
    (leanOnly.toolchain == lean.toolchain)
  BeamTest.Assert.Pure.require "Lean-only lowering should retain its bundle identity"
    (leanOnly.bundleId == lean.identity.generation)
  let leanOnlyDesired : Beam.Cli.DesiredConfig := {
    root, runtime := lean
  }
  let differentPlugin : Beam.Cli.DesiredConfig := {
    leanOnlyDesired with runtime := { lean with plugin := "/other/plugin.so" }
  }
  BeamTest.Assert.Pure.require "configuration hashes should distinguish backend plugins"
    (leanOnlyDesired.configHash != differentPlugin.configHash)
  let replacement := { leanOnlyDesired with runtime := { lean with identity := { lean.identity with generation := "replacement" } } }
  BeamTest.Assert.Pure.require "generation changes at the same execution paths must invalidate session identity"
    (replacement.configHash != leanOnlyDesired.configHash)
  let independent := { lean with identity := { lean.identity with installation := "/independent" } }
  BeamTest.Assert.Pure.require "installation ownership participates in frozen configuration identity"
    (({ leanOnlyDesired with runtime := independent }).configHash != leanOnlyDesired.configHash)
  BeamTest.Assert.Pure.require "matching paths and generations cannot erase installation ownership"
    (!lean.sameRuntime independent)
  BeamTest.Assert.Pure.require "selector aliases do not change execution identity"
    (lean.sameRuntime { lean with toolchain := "alias" })

  let alias := { lean with toolchain := "different diagnostic alias" }
  BeamTest.Assert.Pure.require "selector aliases do not change the project configuration hash"
    (alias.configHash root == lean.configHash root)
  for changed in [{ lean with command := "/other/lean" },
      { lean with plugin := "/other/plugin" }, { lean with daemonBin := "/other/helper" },
      independent, { lean with identity := { lean.identity with generation := "new-generation" } }] do
    BeamTest.Assert.Pure.require "each execution or ownership field changes the runtime binding" (!lean.sameRuntime changed)
    BeamTest.Assert.Pure.require "each execution or ownership field changes the project configuration"
      (lean.configHash root != changed.configHash root)
  BeamTest.Assert.Pure.require "project root participates in the configuration hash"
    (lean.configHash root != lean.configHash "/another/project")
  BeamTest.Assert.Pure.require "CLI and daemon share the same configuration identity"
    (leanOnlyDesired.configHash == lean.configHash root)
  let lowered := Beam.Broker.BrokerConfig.ofRuntime root lean
  BeamTest.Assert.Pure.require "daemon lowering retains the same execution components"
    (lowered.lean?.any fun config => config.command == lean.command && config.plugin == lean.plugin &&
      config.lakeHelper == lean.daemonBin)

private def requireJsonNat (label field : String) (expected : Nat) (json : Json) : IO Unit := do
  let actual ← IO.ofExcept <| json.getObjValAs? Nat field
  require s!"{label}: expected {field}={expected}, got {actual}" (actual == expected)

@[beam_case inprocess "cli.daemon-control.failure-context"]
private def checkDaemonFailureContext : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "daemon-failure-context"
  IO.FS.createDirAll root
  discard <| ensureTestControlDir root
  let registryPath ← Beam.Daemon.registryPath root
  let entry : Beam.Daemon.SessionDescriptor := {
    schemaVersion := Beam.Daemon.registrySchemaVersion
    lifecycle := .live
    daemonId := "daemon-test"
    capability := "test-capability"
    pid := 999999999
    ownerPid := 999999999
    port := 42424
    workspace := {
      workspaceId := Beam.Cli.projectDaemonWorkspaceId
      root := root.toString
      leanCmd := "lean --server"
      plugin := "/beam-fixture/beam-plugin"
      toolchain := "leanprover/lean4:test"
      bundleId := "bundle-test"
    }
    configHash := "config-test"
    daemonBin := "/beam-fixture/beam-daemon-test"
    installationRoot := root.toString
    startedAt := "2026-07-02T00:00:00Z"
  }
  IO.FS.writeFile registryPath ((toJson entry).pretty ++ "\n")
  let startupLog ← Beam.Daemon.daemonStartupLogPath root
  IO.FS.writeFile startupLog "line 1\nline 2\n"
  let detail := "synthetic broker transport failure"
  let failure := brokerTransportFailure detail
  let msg ← Beam.Cli.daemonFailureMessage root failure
  requireSubstring "daemon failure context should include registry path" "Beam daemon registry" msg
  requireSubstring "daemon failure context should include daemon id" "daemonId: daemon-test" msg
  requireSubstring "daemon failure context should mark persisted pids as diagnostic"
    "pid: 999999999 (diagnostic only)" msg
  requireSubstring "daemon failure context should include endpoint" "endpoint: tcp://127.0.0.1:42424" msg
  requireSubstring "daemon failure context should include toolchain" "toolchain: leanprover/lean4:test" msg
  requireSubstring "daemon failure context should include bundle id" "bundleId: bundle-test" msg
  requireSubstring "daemon failure context should include daemon log tail" "Beam daemon log tail" msg
  requireSubstring "daemon failure context should include log contents" "line 2" msg
  requireSubstring "daemon failure context should include incident path" "Beam daemon incident:" msg

  let incidentJson ← readSingleDaemonFailureIncidentJson root
  requireJsonNat "daemon failure incident should use schema version" "schemaVersion" 1 incidentJson
  requireJsonString "daemon failure incident should classify the typed transport failure"
    "kind" "brokerTransportFailure" incidentJson
  requireJsonString "daemon failure incident should retain typed operation context"
    "detail" failure.detail incidentJson
  requireJsonString "daemon failure incident should include root"
    "root" root.toString incidentJson
  requireJsonString "daemon failure incident should include registry path"
    "registryPath" registryPath.toString incidentJson
  let incidentRegistryJson ← IO.ofExcept <| incidentJson.getObjVal? "registry"
  let incidentRegistry ← IO.ofExcept <| fromJson? (α := Beam.Daemon.SessionDescriptor) incidentRegistryJson
  require "daemon failure incident should include daemon id"
    (incidentRegistry.daemonId == "daemon-test")
  require "daemon failure incident must redact the per-generation capability"
    (incidentRegistry.capability == "<redacted>")
  requireJsonString "daemon failure incident should include endpoint summary"
    "registryEndpoint" "tcp://127.0.0.1:42424" incidentJson
  requireJsonString "daemon failure incident should include startup log path"
    "startupLogPath" startupLog.toString incidentJson
  requireJsonString "daemon failure incident should include startup log tail"
    "startupLogTail" "line 1\nline 2" incidentJson

@[beam_case inprocess "cli.daemon-control.unreadable-startup-log"]
private def checkDaemonFailureUnreadableStartupLog : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "daemon-unreadable-startup-log"
  IO.FS.createDirAll root
  discard <| ensureTestControlDir root
  let startupLog ← Beam.Daemon.daemonStartupLogPath root
  IO.FS.createDir startupLog
  let msg ← Beam.Cli.daemonFailureMessage root <|
    brokerTransportFailure "Beam daemon connection closed"
  requireSubstring "unreadable startup log should preserve original daemon failure"
    "Beam daemon connection closed" msg
  requireSubstring "unreadable startup log should still write incident path"
    "Beam daemon incident:" msg
  require "unreadable startup log should not print daemon log tail"
    (!Beam.Cli.hasSubstring msg "Beam daemon log tail")

  let incidentJson ← readSingleDaemonFailureIncidentJson root
  requireJsonString "unreadable startup log incident should classify transport failure"
    "kind" "brokerTransportFailure" incidentJson
  requireJsonNull "unreadable startup log incident should omit startup log path"
    "startupLogPath" incidentJson
  requireJsonNull "unreadable startup log incident should omit startup log tail"
    "startupLogTail" incidentJson

@[beam_case inprocess "cli.daemon-control.typed-failure-classification"]
private def checkTypedDaemonFailureClassification : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "daemon-typed-failure"
  IO.FS.createDirAll root
  discard <| ensureTestControlDir root
  let callbackDetail := "synthetic stream callback failure"
  let callbackMsg ← Beam.Cli.daemonFailureMessage root <|
    { cause := .streamCallback (IO.userError callbackDetail) }
  require "stream callback failure should preserve its detail" (callbackMsg == callbackDetail)
  require "stream callback failure should not create a daemon incident"
    (← sortedIncidentEntries root).isEmpty

  let invalidDetail := "synthetic invalid response"
  let invalidMsg ← Beam.Cli.daemonFailureMessage root <|
    { cause := .invalidResponse invalidDetail }
  requireSubstring "invalid response should include incident path" "Beam daemon incident:" invalidMsg
  let incidentJson ← readSingleDaemonFailureIncidentJson root
  requireJsonString "invalid response incident should retain its typed classification"
    "kind" "invalidBrokerResponse" incidentJson
  requireJsonString "invalid response incident should retain its detail"
    "detail" invalidDetail incidentJson

private def checkProbeFailureDispositions
    (root : System.FilePath) (entry : Beam.Daemon.SessionDescriptor) : IO Unit := do
  let error := IO.userError "probe fixture failure"
  let samples : List (Beam.Broker.BrokerClientFailureCause × Beam.Cli.ProbeFailureDisposition) := [
    (.transport .connect error, .manualRecoveryRequired),
    (.transport .send error, .unresponsive),
    (.transport .receive error, .unresponsive),
    (.invalidResponse "malformed greeting", .unresponsive),
    (.streamCallback error, .unresponsive),
    (.requestTimeout 2000, .unresponsive),
    (.interrupted, .unresponsive)]
  let control ← Beam.Daemon.controlDir root
  let deliveries : List (String × Beam.Broker.BrokerRequestDelivery) := [
    ("not sent", .notSent),
    ("send attempted", .unconfirmed),
    ("response received", .responseReceived (Beam.Broker.Response.success Json.null))]
  for (cause, beforeSendExpected) in samples do
    for (deliveryLabel, delivery) in deliveries do
      let failure : Beam.Broker.BrokerClientFailure := { cause, delivery }
      let expected := match delivery with
        | .notSent => beforeSendExpected
        | .unconfirmed | .responseReceived _ => .unresponsive
      require s!"probe disposition for {repr failure} ({deliveryLabel})"
        (Beam.Cli.probeFailureDisposition failure == expected)
      let blocker := Beam.Cli.RegistryBlocker.unusable entry (.endpointProbeFailed failure)
      let cli := blocker.cliFailure root control (some "original incident context")
      let some data := cli.failure.error.data? | throw <| IO.userError "missing probe failure data"
      requireJsonString "probe failure preserves generation" "generation" entry.daemonId data
      let detail ← IO.ofExcept <| data.getObjValAs? String "detail"
      requireSubstring "probe failure preserves detail" failure.detail detail
      requireJsonString "probe failure preserves incident context" "diagnostics" "original incident context" data
      require "probe failures exit 1" (cli.exitCode == 1)
      match expected with
      | .manualRecoveryRequired =>
          require "manual recovery is conditional, not proof of settlement"
            (cli.failure.error.code == "sessionRecoveryRequired" && cli.remedyCommand?.isSome)
          let precondition ← IO.ofExcept <| data.getObjValAs? String "recoveryPrecondition"
          requireSubstring "all producer lifetimes remain an operator prerequisite" "all other producers" precondition
      | .unresponsive =>
          require "uncertain probes never advertise recovery"
            (cli.failure.error.code == "sessionUnresponsive" && cli.remedyCommand?.isNone &&
              (data.getObjVal? "remedyCommand").toOption.isNone)

private def failureCode (result : Except Beam.Cli.CliFailure α) : String :=
  match result with
  | .ok _ => "ok"
  | .error failure => failure.failure.error.code

private def selectionName : Beam.Cli.RegistrySelection → String
  | .absent => "absent" | .selected _ => "selected" | .draining _ => "draining"
  | .selectorMismatch _ => "selectorMismatch" | .invalid _ => "invalid"

private def observationName : Beam.Cli.RegistryObservation → String
  | .absent => "absent" | .live _ => "live" | .selectorMismatch _ => "selectorMismatch"
  | .unresponsive .. => "unresponsive"
  | .recoveryRequired (.invalid _) => "invalid"
  | .recoveryRequired (.unusable _ (.endpointProbeFailed _)) => "endpointProbeFailed"
  | .recoveryRequired (.unusable _ (.wrongEndpointRoot _)) => "wrongEndpointRoot"
  | .recoveryRequired (.unusable _ (.wrongGeneration _)) => "wrongGeneration"
  | .recoveryRequired (.unusable _ .shutdownUnconfirmed) => "shutdownUnconfirmed"

/-- Session selection, observation, stop, recovery and attachment decide from what was read or
probed; none of these rows needs a registry file, endpoint or lock. -/
@[beam_case pure "cli.daemon-control.session-decisions"]
private def checkSessionDecisions : Except String Unit := do
  let root : System.FilePath := "/beam-fixture/root"
  let dir : System.FilePath := "/beam-fixture/session"
  let entry := testDescriptor root
  let draining := { entry with lifecycle := .draining }
  let connect : Beam.Broker.BrokerClientFailure :=
    { cause := .transport .connect (IO.userError "refused"), delivery := .notSent }
  let sent : Beam.Broker.BrokerClientFailure :=
    { cause := .transport .receive (IO.userError "closed"), delivery := .unconfirmed }
  for (label, read, rootMatches, expected) in [
      ("absent", Beam.Daemon.RegistryRead.absent, true, "absent"),
      ("invalid", .invalid (.unsupportedSchema 999), true, "invalid"),
      ("another root", .current entry, false, "selectorMismatch"),
      ("another root while draining", .current draining, false, "selectorMismatch"),
      ("draining", .current draining, true, "draining"),
      ("live", .current entry, true, "selected")] do
    let selection := Beam.Cli.selectRegistry read rootMatches
    BeamTest.Assert.Pure.require s!"{label} selects {expected}" (selectionName selection == expected)
    -- Only a selected descriptor is probed, exactly once.
    let probe : Beam.Daemon.SessionDescriptor → StateM Nat Beam.Daemon.DaemonGenerationStatus :=
      fun _ => modify (· + 1) *> pure .exact
    let (_, probes) := (selection.observe probe).run 0
    BeamTest.Assert.Pure.require s!"{label} probes {probes} times" (probes == if expected == "selected" then 1 else 0)
  for (status, expected) in [(Beam.Daemon.DaemonGenerationStatus.exact, "live"),
      (.probeFailed connect, "endpointProbeFailed"), (.probeFailed sent, "unresponsive"),
      (.wrongRoot "/elsewhere", "wrongEndpointRoot"), (.wrongGeneration "/beam-fixture/root", "wrongGeneration")] do
    BeamTest.Assert.Pure.require s!"probe status observes {expected}" (observationName (Beam.Cli.observeGeneration entry status) == expected)
  -- Stop fences only a live generation; every other observation is typed.
  for (observation, expected) in [(Beam.Cli.RegistryObservation.absent, "ok"), (.live entry, "ok"),
      (.recoveryRequired (.unusable entry .shutdownUnconfirmed), "sessionShutdownUnconfirmed"),
      (.unresponsive entry sent, "sessionUnresponsive"),
      (.recoveryRequired (.unusable entry (.endpointProbeFailed connect)), "sessionRecoveryRequired")] do
    BeamTest.Assert.Pure.require s!"stop of {observationName observation} is {expected}"
      (failureCode (Beam.Cli.stopTarget root dir observation) == expected)
  BeamTest.Assert.Pure.require "stop of an absent session is no transition" ((Beam.Cli.stopTarget root dir .absent).toOption == some none)
  BeamTest.Assert.Pure.require "stop of a live session targets it" ((Beam.Cli.stopTarget root dir (.live entry)).toOption == some (some entry))
  BeamTest.Assert.Pure.require "stop of another root refuses" (failureCode (Beam.Cli.stopTarget root dir (.selectorMismatch entry)) != "ok")
  -- The fence is written only over the same, still-live generation.
  BeamTest.Assert.Pure.require "the fence drains the exact generation"
    ((Beam.Cli.drainFence root dir entry (.current entry)).toOption == some draining)
  BeamTest.Assert.Pure.require "an existing fence is unconfirmed shutdown"
    (failureCode (Beam.Cli.drainFence root dir entry (.current draining)) == "sessionShutdownUnconfirmed")
  for (label, read) in [("replaced", Beam.Daemon.RegistryRead.current { entry with daemonId := "replacement" }),
      ("removed", .absent), ("unreadable", .invalid (.malformed "fixture"))] do
    match Beam.Cli.drainFence root dir entry read with
    | .ok _ => throw s!"a {label} descriptor was fenced"
    | .error failure => requireSubstringPure s!"a {label} descriptor sends no shutdown" "was not sent" failure.failure.error.message
  -- After the fence commits, delivery is a typed transition, never a failure.
  BeamTest.Assert.Pure.require "acknowledged delivery"
    (match Beam.Cli.ProjectDaemonStopDelivery.ofReply (.ok (.successResult Json.null)) with | .acknowledged => true | _ => false)
  BeamTest.Assert.Pure.require "failed delivery stays a stop transition"
    (match Beam.Cli.ProjectDaemonStopDelivery.ofReply (.error sent) with | .failed _ => true | _ => false)
  -- Recovery quarantines only a descriptor whose endpoint connection was never established.
  BeamTest.Assert.Pure.require "recovery names the recorded generation" (failureCode (Beam.Cli.recoveryGeneration "other" entry) == "invalidParams")
  BeamTest.Assert.Pure.require "recovery accepts the recorded generation" (failureCode (Beam.Cli.recoveryGeneration entry.daemonId entry) == "ok")
  BeamTest.Assert.Pure.require "recovery refuses another root's session" (failureCode (Beam.Cli.recoveryRoot root entry false) != "ok")
  for (status, expected) in [(Beam.Daemon.DaemonGenerationStatus.probeFailed connect, "ok"),
      (.probeFailed sent, "sessionUnresponsive"), (.exact, "setupError"),
      (.wrongRoot "/elsewhere", "setupError"), (.wrongGeneration "/beam-fixture/root", "setupError")] do
    BeamTest.Assert.Pure.require s!"recovery after {repr status} is {expected}"
      (failureCode (Beam.Cli.recoveryDecision root dir entry status) == expected)
  -- A responding generation sends the operator to its owner, never into a stop/recover loop.
  let .error responding := Beam.Cli.recoveryDecision root dir entry .exact
    | throw "recovered a responding generation"
  BeamTest.Assert.Pure.require "a responding generation names its owner and supervisor, and offers no command"
    (responding.remedyCommand?.isNone && responding.failure.error.message ==
      "Beam session daemon-test still responds. Let its original owner finish cleanup, " ++
        "or use its supervisor to stop the original generation. Independently verify that " ++
        "the owner, daemon, and all other producers have stopped before manual recovery")
  -- Attachment uses only a selected generation built for the current target.
  match Beam.Cli.attachTarget root dir .absent with
  | .ok _ => throw "attached to an absent session"
  | .error failure =>
      BeamTest.Assert.Pure.require "an absent owner has its own exit and exact serve remedy"
        (failure.failure.error.code == "noLiveSession" && failure.exitCode == 3 &&
          failure.remedyCommand? == some (Beam.Cli.wrapperSessionCommand root dir .serve))
  for (selection, expected) in [(Beam.Cli.RegistrySelection.selected entry, "ok"),
      (.draining draining, "sessionShutdownUnconfirmed"), (.invalid (.unsupportedSchema 999), "sessionRecoveryRequired")] do
    BeamTest.Assert.Pure.require s!"attach to {selectionName selection} is {expected}"
      (failureCode (Beam.Cli.attachTarget root dir selection) == expected)
  BeamTest.Assert.Pure.require "attach to another root refuses" (failureCode (Beam.Cli.attachTarget root dir (.selectorMismatch entry)) != "ok")
  BeamTest.Assert.Pure.require "attach requires the current target's configuration"
    (failureCode (Beam.Cli.attachConfig root dir entry "another-config") != "ok" &&
      failureCode (Beam.Cli.attachConfig root dir entry entry.configHash) == "ok")
  -- A configuration mismatch stops the recorded owner through its own installation.
  let owned := { entry with installationRoot := "/beam-fixture/old installation" }
  let .error mismatch := Beam.Cli.attachConfig root dir owned "another-config"
    | throw "attached with another configuration"
  BeamTest.Assert.Pure.require "configuration mismatch names the owning installation's stop"
    (mismatch.failure.error.code == "setupError" && mismatch.remedyCommand? == some {
      executable := ("/beam-fixture/old installation" / "bin" / Beam.executableName "lean-beam" : System.FilePath).toString
      arguments := #["--root", "/beam-fixture/root", "--session-dir", "/beam-fixture/session", "stop"] })
  let some data := mismatch.failure.error.data? | throw "configuration mismatch lost its data"
  for (field, value) in [("root", "/beam-fixture/root"), ("sessionDir", "/beam-fixture/session"),
      ("generation", "daemon-test"), ("installationRoot", "/beam-fixture/old installation"),
      ("recordedConfigHash", "config-test"), ("requestedConfigHash", "another-config")] do
    BeamTest.Assert.Pure.require s!"configuration mismatch keeps {field}" ((data.getObjValAs? String field).toOption == some value)
  BeamTest.Assert.Pure.require "configuration mismatch waits for every producer before serve"
    ((data.getObjValAs? String "recoveryPrecondition").toOption == some
      ("Use the original Beam installation at /beam-fixture/old installation to stop its foreground owner. " ++
        "Wait until that owner, its daemon, and all other producers have stopped before starting " ++
        "serve with the desired configuration."))
  requireSubstringPure "configuration mismatch has a fallback without the owning executable"
    "If the owning installation's executable no longer exists, interrupt the original foreground owner or use its supervisor."
    mismatch.failure.error.message
  -- An unusable descriptor has unknown ownership: it names the exact file and offers no command.
  let .error invalid := Beam.Cli.attachTarget root dir (.invalid (.unsupportedSchema 999))
    | throw "attached to an unusable descriptor"
  BeamTest.Assert.Pure.require "an unusable descriptor offers no command"
    (invalid.failure.error.code == "sessionRecoveryRequired" && invalid.remedyCommand?.isNone)
  let some data := invalid.failure.error.data? | throw "an unusable descriptor lost its data"
  for (field, value) in [("root", "/beam-fixture/root"), ("sessionDir", "/beam-fixture/session"),
      ("descriptorPath", (dir / "beam-daemon.json").toString),
      ("recoveryPrecondition",
        "Independently establish that the original owner, daemon, and all other producers have stopped.")] do
    BeamTest.Assert.Pure.require s!"an unusable descriptor keeps {field}: {data.getObjValD field}"
      ((data.getObjValAs? String field).toOption == some value)
  BeamTest.Assert.Pure.require "an unusable descriptor has no generation" (data.getObjVal? "generation").toOption.isNone
  requireSubstringPure "an unusable descriptor is archived only by the operator"
    "Only then archive this exact descriptor to a distinct, unused path; otherwise leave it in place."
    invalid.failure.error.message
  -- A mismatched recovery generation names the recorded one and offers no command.
  let .error generation := Beam.Cli.recoveryGeneration "requested ' generation" entry
    | throw "recovered another generation"
  BeamTest.Assert.Pure.require "a mismatched generation is a usage error without a command"
    (generation.exitCode == 2 && generation.remedyCommand?.isNone &&
      ((generation.failure.error.data?.getD Json.null).getObjValAs? String "generation").toOption == some "daemon-test")
  requireSubstringPure "a mismatched generation names the recorded one"
    "recovery generation 'requested ' generation' does not match recorded generation 'daemon-test'"
    generation.failure.error.message

private def absentAdmission (_ : Beam.Cli.WrapperSessionCommand) (_ _ : System.FilePath)
    (_ : Beam.Daemon.SessionDescriptor) : Beam.Cli.CliM Unit :=
  pure ()

/-- Commands that need an owner, on a selected session directory, with none registered. -/
private def absentSessionCommands (root control : System.FilePath) : IO Unit := do
  let selection := some control
  let .error failure ← (Beam.Cli.withProjectDaemon (fun _ => pure "config") root (fun _ => pure ())
      (explicitControlDir? := selection)).run
    | throw <| IO.userError "attached without an owner"
  require "attachment without an owner is noLiveSession" (failure.failure.error.code == "noLiveSession")
  let .absent ← cliValue <| Beam.Cli.shutdownRegisteredProjectDaemon absentAdmission root selection
    | throw <| IO.userError "stop without an owner changed state"
  let .absent ← cliValue <| Beam.Cli.recoverProjectDaemon absentAdmission root "absent-generation" selection
    | throw <| IO.userError "recovery without an owner changed state"
  let .absent ← Beam.Cli.observeProjectRegistry root selection
    | throw <| IO.userError "status without an owner is not absent"

/-- With no owner, attaching, stopping, recovering and observing write nothing; an exact session
path that is a symbolic link is refused without writing through it. -/
@[beam_case inprocess "cli.daemon-control.absent-session-commands"]
private def checkAbsentSessionCommands : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "absent-session"
  IO.FS.createDirAll root
  let control := scratch / "session"
  absentSessionCommands root control
  require "absent commands create no session directory" !(← control.pathExists)
  Beam.ensurePrivateDir "test Beam session directory" control
  absentSessionCommands root control
  require "absent commands create no lock or descriptor" (← control.readDir).isEmpty
  IO.FS.removeDir control
  let target := scratch / "symlink-target"
  IO.FS.createDirAll target
  symlink target control .dir
  let message ← failureMessage "a symlinked session path"
    (cliValue <| Beam.Cli.recoverProjectDaemon absentAdmission root "absent-generation" (some control))
  requireSubstring "a symlinked session path explains the exact-path boundary" "symbolic links are not accepted" message
  require "a refused symlinked session path writes nothing through it" (← target.readDir).isEmpty

/-- A session directory with POSIX mode 0755 is refused, named by its mode, and left as it is. -/
@[beam_case inprocess "cli.daemon-control.non-private-session-directory" on posix]
private def checkNonPrivateSessionDirectory : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "absent-session"
  IO.FS.createDirAll root
  let control := scratch / "session"
  let selection := some control
  IO.FS.createDirAll control
  IO.setAccessRights control
    { user := { read := true, write := true, execution := true },
      group := { read := true, execution := true }, other := { read := true, execution := true } }
  let message ← failureMessage "a non-private session directory"
    (cliValue <| Beam.Cli.recoverProjectDaemon absentAdmission root "absent-generation" selection)
  requireSubstring "a non-private session directory names its mode" "existing mode is 0755, expected 0700" message
  let attached ← failureMessage "attach over a non-private session directory"
    (cliValue <| Beam.Cli.withProjectDaemon (fun _ => pure "config") root (fun _ => pure ())
      (explicitControlDir? := selection))
  requireSubstring "attach over a non-private session directory names its mode"
    "existing mode is 0755, expected 0700" attached
  require "a refused non-private session directory keeps its mode"
    ((← Beam.observePrivateDir control) == .nonPrivate (.posixMode 0o755))
  require "a refused non-private session directory stays empty" (← control.readDir).isEmpty

/-- Every session command over a descriptor it cannot act on fails with that descriptor's typed
failure and changes nothing in the exact session directory: unusable leaves (undecodable,
directory, symbolic link), a configuration mismatch, an unconfirmed shutdown, and a recovery
generation mismatch, which is refused before ownership admission. -/
@[beam_case inprocess "cli.daemon-control.descriptor-remedies"]
private def checkDescriptorRemedies : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "project ' with spaces"
  IO.FS.createDirAll root
  let control := scratch / "session ' with spaces"
  let registry := control / "beam-daemon.json"
  let selection := some control
  let linked := scratch / "linked-descriptor"
  let admitted ← IO.mkRef 0
  let admit := fun (_ : Beam.Cli.WrapperSessionCommand) (_ _ : System.FilePath) (_ : Beam.Daemon.SessionDescriptor) =>
    (do admitted.modify (· + 1); throw <| Beam.Cli.CliFailure.make "fixtureAdmission" "fixture admission" : Beam.Cli.CliM Unit)
  let desired : Beam.Cli.DesiredConfig := { root, runtime := {
    command := "/missing/lean", plugin := "/missing/plugin", toolchain := "test"
    identity := ⟨"/missing/installation", "test-bundle"⟩, daemonBin := "/missing/beam-daemon" } }
  let attach := Beam.Cli.withProjectDaemon (fun _ => pure "requested-config") root (fun _ => pure ()) selection
  let serve := Beam.Cli.withProjectDaemonOwner (fun _ => pure desired) root selection (fun _ => pure ())
  let stop := discard <| Beam.Cli.shutdownRegisteredProjectDaemon admit root selection
  let recover (generation : String) := discard <| Beam.Cli.recoverProjectDaemon admit root generation selection
  let doctor := Beam.Cli.doctor "." (fun _ => attach.map fun _ => [])
    { explicitRoot? := some root, explicitControlDir? := selection }
  -- Each scenario starts from a fresh private directory holding a lock sentinel and one leaf.
  let prepare (leaf : IO Unit) : IO (Array (String × ByteArray)) := do
    if ← control.pathExists then IO.FS.removeDirAll control
    Beam.ensurePrivateDir "test Beam session directory" control
    IO.FS.writeFile (control / "lock") "fixture lock sentinel"
    leaf
    snapshot control
  let expect (label code : String) (before : Array (String × ByteArray)) (command : Beam.Cli.CliM Unit) :
      IO Beam.Cli.CliFailure := do
    let .error failure ← command.run | throw <| IO.userError s!"{label} succeeded"
    require s!"{label} is {code}, not {failure.failure.error.code}" (failure.failure.error.code == code)
    require s!"{label} changed the session directory" ((← snapshot control) == before)
    pure failure
  let entry := testDescriptor root
  let unusable : List (String × IO Unit) := [
    ("unsupported schema", IO.FS.writeFile registry "{\"schemaVersion\":999}"),
    ("malformed", IO.FS.writeFile registry "{"),
    ("schema-less", IO.FS.writeFile registry "{}"),
    ("directory", do IO.FS.createDirAll registry; IO.FS.writeFile (registry / "keep") "evidence"),
    ("symbolic link", do IO.FS.writeFile linked "do not follow"; symlink linked registry .file)]
  for (leaf, write) in unusable do
    let before ← prepare write
    for (command, code, action) in [("attach", "sessionRecoveryRequired", attach),
        ("serve", "sessionRecoveryRequired", serve), ("stop", "sessionRecoveryRequired", stop),
        ("recover", "setupError", recover "daemon-test"), ("doctor", "sessionRecoveryRequired", doctor)] do
      let failure ← expect s!"{command} over a {leaf} descriptor" code before action
      let some data := failure.failure.error.data? | throw <| IO.userError s!"{command} lost descriptor data"
      requireJsonString s!"{command} names the exact {leaf} descriptor" "descriptorPath" registry.toString data
      if command == "doctor" then
        require "doctor keeps the registry line" (failure.contextLines.contains s!"registry: {registry}")
  require "no unusable descriptor reached ownership admission" ((← admitted.get) == 0)
  require "a linked descriptor is never written through" ((← IO.FS.readFile linked) == "do not follow")
  -- Attachment and doctor refuse another configuration without touching the recorded session.
  let before ← prepare (IO.FS.writeFile registry ((toJson entry).pretty ++ "\n"))
  let stopOwner : Beam.CommandInvocation := {
    executable := (root / "bin" / Beam.executableName "lean-beam").toString
    arguments := #["--root", root.toString, "--session-dir", control.toString, "stop"] }
  for (command, action) in [("attach", attach), ("doctor", doctor)] do
    let failure ← expect s!"{command} with another configuration" "setupError" before action
    require s!"{command} with another configuration stops the recorded owner: \
        {failure.remedyCommand?.map (·.executable)}"
      (failure.remedyCommand? == some stopOwner)
  -- Recovery validates the generation before ownership admission, then admits before acting.
  let failure ← expect "recovery of another generation" "invalidParams" before (recover "other-generation")
  require "recovery of another generation offers no command" failure.remedyCommand?.isNone
  require "a mismatched generation never reaches admission" ((← admitted.get) == 0)
  discard <| expect "recovery of the recorded generation" "fixtureAdmission" before (recover entry.daemonId)
  require "the recorded generation reaches admission once" ((← admitted.get) == 1)
  -- Serve never replaces an unconfirmed shutdown fence.
  let before ← prepare (IO.FS.writeFile registry ((toJson { entry with lifecycle := .draining }).pretty ++ "\n"))
  discard <| expect "serve over an unconfirmed shutdown" "sessionShutdownUnconfirmed" before serve
  -- Another root's session through this selection: commands name its recorded selector, never
  -- probe it, and change nothing. Recovery admits ownership, then refuses the foreign root.
  let other ← do
    IO.FS.createDirAll (scratch / "other project")
    Beam.resolveExistingPath (scratch / "other project")
  let foreign := testDescriptor other
  let before ← prepare (IO.FS.writeFile registry ((toJson foreign).pretty ++ "\n"))
  let .selectorMismatch observed ← Beam.Cli.observeProjectRegistry root selection
    | throw <| IO.userError "status of another root's session is not a selector mismatch"
  require "status keeps the recorded generation" (observed.daemonId == foreign.daemonId)
  require "status changed the session directory" ((← snapshot control) == before)
  let recordedStatus := Beam.Cli.wrapperSessionCommand other control .status
  for (command, action) in [("attach", attach), ("serve", serve), ("stop", stop)] do
    let failure ← expect s!"{command} through another root's session" "setupError" before action
    requireSubstring s!"{command} names the recorded workspace"
      s!"Beam session daemon-test in {control} belongs to workspace {other}" failure.failure.error.message
    require s!"{command} offers the recorded exact selector" (failure.remedyCommand? == some recordedStatus)
  let admitAny := fun (_ : Beam.Cli.WrapperSessionCommand) (_ _ : System.FilePath) (_ : Beam.Daemon.SessionDescriptor) =>
    (pure () : Beam.Cli.CliM Unit)
  let failure ← expect "recovery through another root" "setupError" before
    (discard <| Beam.Cli.recoverProjectDaemon admitAny root foreign.daemonId selection)
  require "recovery through another root names the generation and the recorded root"
    (failure.failure.error.message ==
      s!"selected root {root} is not the workspace in session daemon-test; recorded workspace root: {other}")
  -- Serve refuses a symbolic-link startup log before it spawns a daemon or publishes a descriptor:
  -- the configured daemon binary does not exist, so any later failure would read differently.
  let logTarget := scratch / "startup-log-target"
  IO.FS.writeFile logTarget "keep these bytes"
  let before ← prepare (symlink logTarget (control / "beam-daemon-startup.log") .file)
  let refused ← failureMessage "serve over a symbolic-link startup log" (cliValue serve)
  requireSubstring "serve names the unsafe startup log"
    s!"unsafe Beam daemon startup log {control / "beam-daemon-startup.log"}: symbolic links are not accepted"
    refused
  require "a refused startup log leaves the session directory unchanged" ((← snapshot control) == before)
  require "a refused startup log is never written through" ((← IO.FS.readFile logTarget) == "keep these bytes")

@[beam_case inprocess "cli.daemon-control.recovery-generation-recheck" needs "loopback"]
private def checkRecoveryGenerationRecheck : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "recovery-generation-test"
  IO.FS.createDirAll root
  let endpoint ← withBrokerListener fun _ endpoint => pure endpoint
  let .tcp port := endpoint
  writeTestRegistryEntry root port
  let registry ← Beam.Daemon.registryPath root
  let .current entry ← Beam.Daemon.readRegistry root
    | throw <| IO.userError "missing recovery fixture descriptor"
  let replacements : List (String × Beam.Daemon.SessionDescriptor) := [
    ("generation", { entry with daemonId := "replacement-generation", capability := "replacement-capability" }),
    ("capability", { entry with capability := "replacement-capability" }),
    ("root", { entry with workspace := { entry.workspace with root := (root / "different-workspace").toString } }),
    ("installation", { entry with installationRoot := (root / "different-installation").toString })]
  for (label, replacement) in replacements do
    IO.FS.writeFile registry ((toJson entry).pretty ++ "\n")
    let replacementText := (toJson replacement).pretty ++ "\n"
    let admit := fun (_ : Beam.Cli.WrapperSessionCommand) (_ _ : System.FilePath) (_ : Beam.Daemon.SessionDescriptor) =>
      (show Beam.Cli.CliM Unit from do IO.FS.writeFile registry replacementText)
    let failure ← expectCliErrorMessage s!"recovery must recheck the {label}" <|
      Beam.Cli.recoverProjectDaemon admit root entry.daemonId
    requireSubstring "recovery descriptor recheck" "descriptor changed" failure
    require "recovery must preserve the replacement descriptor"
      ((← IO.FS.readFile registry) == replacementText)
  let control ← Beam.Daemon.controlDir root
  for leaf in ← control.readDir do
    require "recovery must not quarantine a replacement generation"
      (!leaf.fileName.startsWith "beam-daemon.recovered-")

@[beam_case inprocess "cli.daemon-control.serve-does-not-probe" needs "loopback"]
private def checkServeDoesNotProbe : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "serve-no-probe ' quoted"
  let runtime : Beam.Runtime.Description := {
    command := "/missing/lean", plugin := "/missing/plugin", toolchain := "test"
    identity := ⟨"/missing/installation", "test-bundle"⟩
    daemonBin := "/missing/beam-daemon"
  }
  let desired : Beam.Cli.DesiredConfig := { root, runtime }
  for matching in [true, false] do
    withBrokerListener (fun listener endpoint => do
      let .tcp port := endpoint
      writeTestRegistryEntry root port
      let registry ← Beam.Daemon.registryPath root
      let .current entry ← Beam.Daemon.readRegistry root
        | throw <| IO.userError "missing serve admission fixture"
      let entry := { entry with configHash := if matching then desired.configHash else "different-config" }
      let original := (toJson entry).pretty ++ "\n"
      IO.FS.writeFile registry original
      let result ← (Beam.Cli.withProjectDaemonOwner (fun _ => pure desired) root none
        (fun _ => pure ())).run
      -- Only our marker may be queued on this otherwise silent listener. A hidden probe would
      -- leave an earlier connection here, even if its timeout or failure were later ignored.
      let marker ← Beam.Broker.Transport.connect endpoint
      try
        Beam.Broker.Transport.sendMsg marker "no-serve-probe"
        let accepted ← Beam.Broker.Transport.accept listener
        try
          let deadline := (← IO.monoNanosNow) + 5000000000
          require "serve must not connect to the recorded endpoint"
            ((← Beam.Broker.Transport.recvMsgUntil accepted deadline) == some "no-serve-probe")
        finally
          Beam.Broker.Transport.closeConnection accepted
      finally
        Beam.Broker.Transport.closeConnection marker
      let .error failure := result | throw <| IO.userError "serve replaced an existing descriptor"
      require "existing descriptors produce setupError" (failure.failure.error.code == "setupError")
      let control ← Beam.Daemon.controlDir root
      require "serve gives the exact status selector"
        (failure.remedyCommand? == some (Beam.Cli.wrapperSessionCommand root control .status))
      let some data := failure.failure.error.data? | throw <| IO.userError "missing serve failure data"
      requireJsonString "serve preserves recorded generation" "generation" entry.daemonId data
      requireJsonString "serve identifies recorded configuration" "recordedConfigHash" entry.configHash data
      requireJsonString "serve identifies requested configuration" "requestedConfigHash" desired.configHash data
      require "serve preserves descriptor bytes" ((← IO.FS.readFile registry) == original)
    ) (backlog := 3)

/-- A daemon that never reports readiness fails `serve` once the startup timeout elapses: the owner
stops it and publishes no descriptor. The stand-in records its pid, then hangs. -/
@[beam_case inprocess "cli.daemon-control.startup-timeout" on posix]
private def checkStartupTimeout : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "startup-timeout"
  IO.FS.createDirAll root
  let peer ← BeamTest.Fixture.Program.peer
  let pidFile := scratch / "daemon.pid"
  let daemon := scratch / "silent-daemon"
  IO.FS.writeFile daemon s!"#!/bin/sh\nexec '{peer.path}' write '{pidFile}' '\{pid}' hang\n"
  IO.setAccessRights daemon { user := { read := true, write := true, execution := true } }
  let runtime : Beam.Runtime.Description := {
    command := "/missing/lean", plugin := "/missing/plugin", toolchain := "test"
    identity := ⟨"/missing/installation", "test-bundle"⟩, daemonBin := daemon
  }
  let started ← IO.monoMsNow
  let message ← failureMessage "silent daemon start" <|
    (Beam.Cli.withProjectDaemonOwner (fun _ => pure { root, runtime }) root none
      (fun _ => pure ()) (startupTimeoutMs := 2000)).run
  require s!"the failure names the timeout: {message}"
    (message.contains "Beam daemon did not report readiness before timeout")
  require "the timeout bounds the wait" ((← IO.monoMsNow) - started < 20000)
  let some pid := (← IO.FS.readFile pidFile).trimAscii.toString.toNat?
    | throw <| IO.userError "the silent daemon never started"
  require "the silent daemon was stopped" (!(← BeamTest.Fixture.processExists pid.toUInt32))
  let .absent ← Beam.Daemon.readRegistry root
    | throw <| IO.userError "a daemon that never reported readiness was published"

@[beam_case inprocess "cli.daemon-control.unconfirmed-shutdown" needs "loopback"]
private def checkUnconfirmedShutdown : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "unconfirmed-shutdown ' quoted"
  let endpoint ← withBrokerListener fun _ endpoint => pure endpoint
  let .tcp port := endpoint
  writeTestRegistryEntry root port
  let registry ← Beam.Daemon.registryPath root
  let control ← Beam.Daemon.controlDir root
  let .current original ← Beam.Daemon.readRegistry root
    | throw <| IO.userError "missing shutdown fixture descriptor"
  let entry := { original with lifecycle := .draining }
  let bytes := (toJson entry).pretty ++ "\n"
  IO.FS.writeFile registry bytes
  match ← Beam.Cli.observeProjectRegistry root with
  | .recoveryRequired (.unusable observed .shutdownUnconfirmed) =>
      require "shutdown observation preserves the generation" (observed == entry)
  | _ => throw <| IO.userError "unfinished shutdown must not promise an active owner"
  require "status preserves the unconfirmed shutdown descriptor" ((← IO.FS.readFile registry) == bytes)
  let .error doctorFailure ← (Beam.Cli.doctor root
      (fun _ => throw <| Beam.Cli.CliFailure.setup "fixture inspection unavailable")
      { explicitRoot? := some root }).run
    | throw <| IO.userError "doctor fixture inspection unexpectedly succeeded"
  let diagnostics := doctorFailure.contextLines
  require "doctor reports unconfirmed shutdown without prescribing recovery"
    (diagnostics.contains "daemon status: shutdown completion unconfirmed")
  require "doctor retains the exact shutdown generation"
    (diagnostics.contains s!"daemon generation: {entry.daemonId}")
  require "doctor preserves the unconfirmed shutdown descriptor" ((← IO.FS.readFile registry) == bytes)
  let actions : List (String × Beam.Cli.CliM Unit) := [
    ("repeated stop", do
      discard <| Beam.Cli.shutdownRegisteredProjectDaemon (fun _ _ _ _ => pure ()) root),
    ("attachment", Beam.Cli.withProjectDaemon (fun _ => pure entry.configHash) root
      (fun _ => throw <| Beam.Cli.CliFailure.internal (IO.userError "unexpected attachment")))]
  for (label, action) in actions do
    let .error failure ← action.run | throw <| IO.userError s!"{label} ignored the shutdown fence"
    require label (failure.exitCode == 1 && failure.failure.error.code == "sessionShutdownUnconfirmed")
    requireSubstring "shutdown does not infer owner death" "completion is unconfirmed" failure.failure.error.message
    require "shutdown remedy observes the exact session instead of recovering it"
      (failure.remedyCommand? == some (Beam.Cli.installationSessionCommand
        (System.FilePath.mk entry.installationRoot) root control .status))
    let some data := failure.failure.error.data? | throw <| IO.userError "missing shutdown recovery data"
    requireJsonString "shutdown recovery generation" "generation" entry.daemonId data
    require "conditional shutdown recovery selects the owning installation"
      ((data.getObjValAs? Beam.CommandInvocation "recoveryCommand").toOption ==
        some (Beam.Cli.installationSessionCommand (System.FilePath.mk entry.installationRoot)
          root control (.recoverGeneration entry.daemonId)))
    let precondition ← IO.ofExcept <| data.getObjValAs? String "recoveryPrecondition"
    requireSubstring "all producers must stop before recovery" "all other producers" precondition
    require "observation preserves the shutdown fence" ((← IO.FS.readFile registry) == bytes)
  -- This fixture owns no processes. Its closed endpoint and complete lack of producers are
  -- independently established here; the observation above does not establish those facts.
  match ← cliValue <| Beam.Cli.recoverProjectDaemon (fun _ _ _ _ => pure ()) root entry.daemonId with
  | .recoveredGeneration generation archived =>
      require "manual recovery retains the exact shutdown generation" (generation == entry.daemonId)
      require "manual recovery preserves shutdown evidence" ((← IO.FS.readFile archived) == bytes)
  | _ => throw <| IO.userError "explicit shutdown recovery did not quarantine the fixture"
  require "explicit recovery removes the original fence" (!(← registry.pathExists))

/-- A descriptor whose authenticated endpoint answers for another root: `stop` and recovery each
probe it with `stats` only, refuse with their typed failure, and preserve the descriptor bytes. -/
@[beam_case inprocess "cli.daemon-control.wrong-root-endpoint" needs "loopback"]
private def checkWrongRootEndpoint : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "wrong-root-endpoint"
  let elsewhere := scratch / "served-elsewhere"
  IO.FS.createDirAll root
  IO.FS.createDirAll elsewhere
  let elsewhere ← Beam.resolveExistingPath elsewhere
  withBrokerListener fun listener endpoint => do
    let .tcp port := endpoint
    writeTestRegistryEntry root port
    let registry ← Beam.Daemon.registryPath root
    let .current entry ← Beam.Daemon.readRegistry root
      | throw <| IO.userError "missing wrong-root fixture descriptor"
    let bytes ← IO.FS.readBinFile registry
    let stats := Json.mkObj [("root", toJson elsewhere.toString), ("daemonIdentity", toJson entry.identity)]
    -- Answer one connection as the recorded generation, serving `elsewhere`, and return its request.
    let answerOnce : IO (Task (Except IO.Error String)) := Beam.dedicatedTask do
      let conn ← Beam.Broker.Transport.accept listener
      try
        Beam.Broker.Transport.sendMsg conn <| (toJson <| Beam.Broker.ServerHello.current entry.identity).compress
        let request ← Beam.Broker.Transport.recvMsg conn
        Beam.Broker.Transport.sendMsg conn <|
          (toJson <| Beam.Broker.StreamMessage.response none (Beam.Broker.Response.success stats)).compress
        pure request
      finally Beam.Broker.Transport.closeConnection conn
    let actions : List (String × String × String × Beam.Cli.CliM Unit) := [
      ("stop", "sessionRecoveryRequired", s!"the recorded endpoint serves another root: {elsewhere}",
        discard <| Beam.Cli.shutdownRegisteredProjectDaemon (fun _ _ _ _ => pure ()) root),
      ("recovery", "setupError",
        s!"Beam session {entry.daemonId} has an authenticated endpoint that serves another root " ++
          s!"({elsewhere}); recovery preserved the descriptor",
        discard <| Beam.Cli.recoverProjectDaemon (fun _ _ _ _ => pure ()) root entry.daemonId)]
    for (label, code, message, action) in actions do
      let answered ← answerOnce
      let .error failure ← action.run | throw <| IO.userError s!"{label} accepted another root's endpoint"
      let request ← IO.ofExcept (← IO.wait answered)
      let request ← IO.ofExcept <| Json.parse request >>= fromJson? (α := Beam.Broker.Request)
      require s!"{label} only probes the endpoint" (request.payload.op.key == "stats")
      require s!"{label} is {code}, not {failure.failure.error.code}" (failure.failure.error.code == code)
      requireSubstring s!"{label} names the root the endpoint serves" message failure.failure.error.message
      require s!"{label} preserves the descriptor bytes" ((← IO.FS.readBinFile registry) == bytes)

@[beam_case inprocess "cli.daemon-control.typed-registry-reads"]
private def checkTypedRegistryReads : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "typed-registry-test"
  IO.FS.createDirAll root
  discard <| ensureTestControlDir root
  let registryPath ← Beam.Daemon.registryPath root

  match ← Beam.Daemon.readRegistry root with
  | .absent => pure ()
  | state => throw <| IO.userError s!"missing registry was classified as {state.status}"

  IO.FS.writeFile registryPath "{\"daemonId\":\"legacy\"}\n"
  match ← Beam.Daemon.readRegistry root with
  | .invalid .missingSchema => pure ()
  | state => throw <| IO.userError s!"schema-less descriptor was classified as {state.status}"

  IO.FS.writeFile registryPath "{\"schemaVersion\":999}\n"
  match ← Beam.Daemon.readRegistry root with
  | .invalid (.unsupportedSchema 999) => pure ()
  | state => throw <| IO.userError s!"unsupported registry was classified as {state.status}"

  IO.FS.writeFile registryPath "{\"schemaVersion\":2}\n"
  match ← Beam.Daemon.readRegistry root with
  | .invalid (.unsupportedSchema 2) => pure ()
  | state => throw <| IO.userError s!"superseded multi-workspace registry was classified as {state.status}"

  IO.FS.writeFile registryPath "{\"schemaVersion\":\"one\"}\n"
  match ← Beam.Daemon.readRegistry root with
  | .invalid (.malformed detail) =>
      require "mistyped registry schemaVersion should be malformed"
        (detail.contains "invalid registry schemaVersion")
  | state => throw <| IO.userError s!"mistyped registry version was classified as {state.status}"

  IO.FS.writeFile registryPath "{"
  match ← Beam.Daemon.readRegistry root with
  | .invalid (.malformed detail) =>
      require "malformed registry should preserve parse context" (detail.contains "invalid registry JSON")
  | state => throw <| IO.userError s!"malformed registry was classified as {state.status}"

  IO.FS.writeFile registryPath
    ("{\"schemaVersion\":" ++ toString Beam.Daemon.registrySchemaVersion ++ "}\n")
  match ← Beam.Daemon.readRegistry root with
  | .invalid (.malformed detail) =>
      require "incomplete current registry should preserve schema context"
        (detail.contains "invalid registry schema")
  | state => throw <| IO.userError s!"incomplete registry was classified as {state.status}"

  writeTestRegistryEntry root
  match ← Beam.Daemon.readRegistry root with
  | .current entry =>
      require "current registry should preserve its generation capability"
        (entry.capability == "test-capability")
      checkProbeFailureDispositions root entry
  | state => throw <| IO.userError s!"current registry was classified as {state.status}"

  let longGeneration := String.ofList <| List.replicate 100000 'x'
  match ← (Beam.Cli.recoverProjectDaemon
      (fun _ _ _ _ => throw <| Beam.Cli.CliFailure.internal
        (IO.userError "mismatched generation reached ownership admission")) root longGeneration).run with
  | .ok _ => throw <| IO.userError "long mismatched generation unexpectedly recovered"
  | .error failure =>
      require "long recovery generation is a bounded usage failure"
        (failure.exitCode == 2 && failure.failure.error.code == "invalidParams" &&
          failure.failure.error.message.length < 1024)
      let some data := failure.failure.error.data? | throw <| IO.userError "missing recovery argument data"
      let argument ← IO.ofExcept <| data.getObjVal? "argument"
      requireJsonString "recovery argument field" "field" "generation" argument
      let omitted ← IO.ofExcept <| argument.getObjValAs? Nat "omittedChars"
      require "long recovery generation keeps omitted length" (omitted == 99872)
      require "local response must not echo the complete recovery generation" ((toJson (Beam.Broker.Response.errorResult failure.failure)).compress.length < 2048)

  let validText ← IO.FS.readFile registryPath
  let validJson ← IO.ofExcept <| Json.parse validText
  let eraseObjectField (json : Json) (field : String) : Json :=
    match json with
    | .obj fields => .obj (fields.erase field)
    | other => other
  let expectMalformedRegistry (label needle : String) (json : Json) : IO Unit := do
    IO.FS.writeFile registryPath json.compress
    match ← Beam.Daemon.readRegistry root with
    | .invalid (.malformed detail) =>
        require label (detail.contains needle)
    | state => throw <| IO.userError s!"{label}: descriptor was classified as {state.status}"
    require s!"{label}: malformed descriptor should be preserved"
      ((← IO.FS.readFile registryPath) == json.compress)

  expectMalformedRegistry "missing daemon binary should fail the typed boundary"
    "invalid registry schema" (eraseObjectField validJson "daemonBin")
  expectMalformedRegistry "missing installation ownership should fail the typed boundary"
    "invalid registry schema" (eraseObjectField validJson "installationRoot")
  expectMalformedRegistry "relative installation ownership should fail the typed boundary"
    "owning installation root must be absolute"
    (validJson.setObjVal! "installationRoot" (toJson "relative/installation"))
  let previous := eraseObjectField (validJson.setObjVal! "schemaVersion" (toJson (4 : Nat)))
    "installationRoot"
  IO.FS.writeFile registryPath previous.compress
  match ← Beam.Daemon.readRegistry root with
  | .invalid (.unsupportedSchema 4) => pure ()
  | state => throw <| IO.userError s!"descriptor without typed ownership was classified as {state.status}"
  require "superseded descriptor remains preserved" ((← IO.FS.readFile registryPath) == previous.compress)

  let workspaceJson ← IO.ofExcept <| validJson.getObjVal? "workspace"
  for field in #["rocqCmd", "unexpected"] do
    expectMalformedRegistry s!"workspace descriptor rejects undeclared field {field}"
      field <| validJson.setObjVal! "workspace" <|
        workspaceJson.setObjVal! field (toJson "coq-lsp")
  expectMalformedRegistry "session descriptor rejects undeclared fields"
    "unexpected" (validJson.setObjVal! "unexpected" (toJson true))
  expectMalformedRegistry "missing bundle id should fail the typed boundary"
    "invalid registry schema" <|
      validJson.setObjVal! "workspace" (eraseObjectField workspaceJson "bundleId")
  for field in #["leanCmd", "plugin", "toolchain"] do
    expectMalformedRegistry s!"workspace descriptor requires {field}"
      field <| validJson.setObjVal! "workspace" (eraseObjectField workspaceJson field)
    expectMalformedRegistry s!"workspace descriptor rejects null {field}"
      "invalid registry schema" <| validJson.setObjVal! "workspace" <|
        workspaceJson.setObjVal! field Json.null
  expectMalformedRegistry "empty bundle id should fail descriptor validation"
    "bundle id must not be empty" <|
      validJson.setObjVal! "workspace" <| workspaceJson.setObjVal! "bundleId" (toJson "")
  expectMalformedRegistry "empty daemon binary should fail descriptor validation"
    "daemon binary must not be empty" <| validJson.setObjVal! "daemonBin" (toJson "")
  expectMalformedRegistry "empty Lean command should fail descriptor validation"
    "Lean command must not be empty" <|
      validJson.setObjVal! "workspace" <| workspaceJson.setObjVal! "leanCmd" (toJson "")
  expectMalformedRegistry "empty Lean plugin should fail descriptor validation"
    "Lean plugin must not be empty" <|
      validJson.setObjVal! "workspace" <| workspaceJson.setObjVal! "plugin" (toJson "")
  expectMalformedRegistry "empty Lean toolchain should fail descriptor validation"
    "Lean toolchain must not be empty" <|
      validJson.setObjVal! "workspace" <| workspaceJson.setObjVal! "toolchain" (toJson "")

  let missingPortJson :=
    eraseObjectField validJson "port"
  IO.FS.writeFile registryPath missingPortJson.compress
  match ← Beam.Daemon.readRegistry root with
  | .invalid (.malformed detail) =>
      require "missing current endpoint should fail the typed boundary"
        (detail.contains "invalid registry schema")
  | state => throw <| IO.userError s!"endpoint-less registry was classified as {state.status}"

  IO.FS.writeFile registryPath <|
    (validJson.setObjVal! "port" (toJson 65536)).compress
  match ← Beam.Daemon.readRegistry root with
  | .invalid (.malformed detail) =>
      require "out-of-range current endpoint should fail the typed boundary"
        (detail.contains "invalid registry schema")
  | state => throw <| IO.userError s!"out-of-range endpoint was classified as {state.status}"

  expectMalformedRegistry "port zero should fail descriptor validation"
    "port must be in range 1-65535" <| validJson.setObjVal! "port" (toJson 0)

  IO.FS.writeFile registryPath <|
    (validJson.setObjVal! "workspace" (Json.mkObj [])).compress
  match ← Beam.Daemon.readRegistry root with
  | .invalid (.malformed detail) =>
      require "incomplete workspace descriptors should fail the typed boundary"
        (detail.contains "invalid registry schema")
  | state => throw <| IO.userError s!"empty workspace descriptor was classified as {state.status}"

  IO.FS.writeFile registryPath validText
  let debug ← Beam.Daemon.daemonDebugContextJson root
  let debugRegistry ← IO.ofExcept <| debug.getObjVal? "registry"
  requireJsonString "daemon debug context must redact its capability"
    "capability" "<redacted>" debugRegistry

  let symlinkTarget := root / "registry-symlink-target.json"
  let targetText := validText
  IO.FS.writeFile symlinkTarget targetText
  IO.FS.removeFile registryPath
  symlink symlinkTarget registryPath .file
  match ← Beam.Daemon.readRegistry root with
  | .invalid (.unsafeLeaf detail) =>
      requireSubstring "symlinked registry detail" "symbolic links are not accepted" detail
  | state => throw <| IO.userError s!"symlinked registry was classified as {state.status}"
  requireSubstring "stop should reject a symlinked registry"
    "symbolic links are not accepted"
    (← expectCliErrorMessage "symlinked stop" <| Beam.Cli.shutdownRegisteredProjectDaemon (fun _ _ _ _ => pure ()) root)
  requireSubstring "recovery should reject a symlinked registry"
    "symbolic links are not accepted"
    (← expectCliErrorMessage "symlinked recover" <| Beam.Cli.recoverProjectDaemon (fun _ _ _ _ => pure ()) root "fixture-generation")
  require "registry operations must not mutate a symlink target"
    ((← IO.FS.readFile symlinkTarget) == targetText)

@[beam_case inprocess "cli.daemon-control.incident-retention"]
private def checkDaemonFailureIncidentRetention : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "daemon-incident-retention"
  IO.FS.createDirAll root
  discard <| ensureTestControlDir root
  let incidentDir ← Beam.Daemon.daemonFailureIncidentDir root
  Beam.ensurePrivateDir "test Beam daemon incident directory" incidentDir
  for i in [0:55] do
    IO.FS.writeFile (incidentDir / s!"000000000000000000{i}.json") "{}\n"
  let msg ← Beam.Cli.daemonFailureMessage root <|
    brokerTransportFailure "Beam daemon connection closed"
  requireSubstring "retention failure should include incident path" "Beam daemon incident:" msg
  let entries ← sortedIncidentEntries root
  require s!"daemon incident retention should keep 50 files, got {entries.size}" (entries.size == 50)
  let newIncidents := entries.filter (fun entry => entry.fileName.contains "brokerTransportFailure")
  require "daemon incident retention should keep newly written incident"
    (newIncidents.size == 1)
  let some newIncident := newIncidents[0]?
    | throw <| IO.userError "expected retained daemon failure incident entry"
  require "daemon incident filename should use sortable timestamp prefix"
    (newIncident.fileName.startsWith "incident-")

@[beam_case inprocess "cli.daemon-control.doctor-incident-lines"]
private def checkDoctorDaemonFailureIncidentLines : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "doctor-daemon-incidents"
  IO.FS.createDirAll root
  let absentLines ← Beam.Cli.daemonFailureIncidentDoctorLines root
  require "doctor should report no daemon incidents when directory is absent"
    (absentLines == ["daemon incidents: none"])

  discard <| ensureTestControlDir root
  discard <| Beam.Cli.daemonFailureMessage root <|
    brokerTransportFailure "Beam daemon connection closed"
  let lines ← Beam.Cli.daemonFailureIncidentDoctorLines root
  require s!"doctor should report one recent daemon incident, got {lines}"
    (lines.head? == some "daemon incidents: 1 recent")
  let some incidentLine := lines.tail?.bind (·.head?)
    | throw <| IO.userError s!"doctor should include daemon incident path line, got {lines}"
  requireSubstring "doctor daemon incident line should include prefix"
    "daemon incident: " incidentLine
  requireSubstring "doctor daemon incident line should include incident directory"
    "daemon-failures" incidentLine

/-- Project doctor keeps the session report when Lean setup cannot be inspected, never writes,
and reports the same diagnostics as text and JSON. -/
@[beam_case inprocess "cli.daemon-control.project-doctor-report"]
private def checkProjectDoctorReport : IO Unit := withScratchDir fun scratch => do
  let project := scratch / "project"
  IO.FS.createDirAll project
  let opts : Beam.Cli.CliOptions := { explicitRoot? := some project }
  let doctor (opts : Beam.Cli.CliOptions) (inspect : System.FilePath → Beam.Cli.CliM (List String))
      (json : Bool) : IO (String × Except Beam.Cli.CliFailure Unit) :=
    IO.FS.withIsolatedStreams (Beam.Cli.doctor "/beam-home" inspect opts json).run
  let failed (label : String) (result : Except Beam.Cli.CliFailure Unit) : IO Beam.Cli.CliFailure := do
    let .error failure := result | throw <| IO.userError s!"{label}: doctor succeeded"
    pure failure
  let defaultControl ← Beam.Daemon.controlDirFor project none
  let (out, result) ← doctor opts (fun _ => throw <| .setup "fixture target is unavailable locally") true
  let failure ← failed "unavailable target" result
  require s!"doctor keeps the inspection failure: {failure.failure.error.message}"
    (failure.failure.error.message == "fixture target is unavailable locally")
  require s!"an unavailable target keeps the session report: {failure.contextLines}"
    (failure.contextLines.contains "daemon status: absent" && failure.contextLines.contains "daemon incidents: none")
  require "a failed inspection prints nothing itself" (out == "")
  -- The selected session holds an unsupported descriptor and an incident; Lean markers are missing.
  let control := scratch / "selected-session"
  let registry ← Beam.Daemon.registryPathFor project (some control)
  let incident := control / "daemon-failures" / "20261016-fixture.json"
  for dir in [control, control / "daemon-failures"] do
    Beam.ensurePrivateDir "test Beam session directory" dir
  BeamTest.Fixture.writeFixtureFile control (registry.fileName.getD "") "{\"schemaVersion\":999}"
  BeamTest.Fixture.writeFixtureFile control "daemon-failures/20261016-fixture.json" "{}\n"
  IO.setAccessRights registry { user := { read := true, write := true } }
  let before ← BeamTest.Fixture.snapshot control
  let selected := { opts with explicitControlDir? := some control }
  let unresolved : System.FilePath → Beam.Cli.CliM (List String) := fun root =>
    throw <| .setup s!"could not resolve Lean project at {root}"
  let failure ← failed "missing markers" (← doctor selected unresolved true).2
  require "doctor keeps the inspection failure"
    (failure.failure.error.message == s!"could not resolve Lean project at {project}")
  let lines := failure.contextLines
  for line in [s!"registry: {registry}", "daemon status: recovery required", s!"daemon incident: {incident}"] do
    require s!"missing markers keep {line}: {lines}" (lines.contains line)
  require s!"missing markers keep the descriptor problem: {lines}"
    (lines.any (·.contains "unsupported session descriptor schemaVersion 999"))
  -- Text and JSON carry the same diagnostics, in either JSON format.
  let present : System.FilePath → Beam.Cli.CliM (List String) := fun _ => pure ["target membership: present"]
  let (text, result) ← doctor selected present false
  let .ok () := result | throw <| IO.userError "doctor failed with a present target"
  let textLines := (text.splitOn "\n").filter (!·.isEmpty)
  require s!"text diagnostics end with the inspection: {textLines}" (textLines.getLast? == some "target membership: present")
  for format in [Beam.Cli.JsonOutputFormat.compact, .pretty] do
    let (json, result) ← doctor { selected with jsonOutputFormat := format } present true
    let .ok () := result | throw <| IO.userError "doctor --json failed with a present target"
    let diagnostics := (Json.parse json >>= (·.getObjVal? "result") >>=
      (·.getObjValAs? (List String) "diagnostics")).toOption
    require s!"JSON diagnostics equal the text report: {json}" (diagnostics == some textLines)
    require "the JSON format follows the selection" (decide ((json.trimAscii.toString.splitOn "\n").length > 1) == (format == .pretty))
  require "doctor never writes the selected session" ((← BeamTest.Fixture.snapshot control) == before)
  require "doctor never creates the default session" !(← defaultControl.pathExists)

@[beam_case inprocess "cli.daemon-control.incident-does-not-recreate-root"]
private def checkDaemonFailureIncidentDoesNotRecreateRoot : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "daemon-incident-deleted-root"
  IO.FS.createDirAll root
  let control ← ensureTestControlDir root
  IO.FS.removeDirAll root
  let msg ← Beam.Cli.daemonFailureMessage root
    (brokerTransportFailure "Beam daemon connection closed") (some control)
  require "incident logging should preserve the original transport detail"
    (msg.contains "Beam daemon connection closed")
  require "incident logging must not recreate a deleted project root"
    (!(← root.pathExists))

@[beam_case inprocess "cli.daemon-control.path-canonicalization"
    bug "T1-5 N2" "creation-path resolution should canonicalize the longest existing ancestor" in windows]
private def checkPathCanonicalization : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "canonical-root"
  let alias := scratch / "canonical-alias"
  let dotdotAlias := scratch / "dotdot-alias"
  let missingUnderRoot := root / "missing" / "session"
  let missingUnderAlias := alias / "missing" / "session"
  IO.FS.createDirAll root
  symlink root alias .dir
  IO.FS.createDir (root / "existing")
  symlink (root / "existing") dotdotAlias .dir
  require "canonical path equality should treat symlinked workspace roots as the same path"
    (← Beam.sameFilePath root alias)
  require "missing paths should fall back to exact text equality"
    (!(← Beam.sameFilePath missingUnderRoot missingUnderAlias))
  let resolvedBeforeCreation ← Beam.resolvePathForCreation missingUnderAlias
  let expectedBeforeCreation := (← Beam.resolveExistingPath root) / "missing" / "session"
  require s!"creation-path resolution should canonicalize the longest existing ancestor: \
      {resolvedBeforeCreation} is not {expectedBeforeCreation}"
    (resolvedBeforeCreation == expectedBeforeCreation)
  IO.FS.createDirAll missingUnderAlias
  let resolvedAfterCreation ← Beam.resolveExistingPath missingUnderAlias
  require "creation-path identity should remain stable after creating the missing suffix"
    (resolvedAfterCreation == resolvedBeforeCreation)
  let missingAfterSymlinkDotdot := dotdotAlias / ".." / "dotdot-missing" / "session"
  let resolvedAfterSymlinkDotdot ← Beam.resolvePathForCreation missingAfterSymlinkDotdot
  let expectedAfterSymlinkDotdot :=
    ((← Beam.resolveExistingPath root) / "dotdot-missing" / "session").normalize
  require "creation-path resolution should preserve filesystem semantics for symlink followed by dotdot"
    (resolvedAfterSymlinkDotdot == expectedAfterSymlinkDotdot)
  IO.FS.createDirAll missingAfterSymlinkDotdot
  require "symlink-dotdot path identity should remain stable after creation"
    ((← Beam.resolveExistingPath missingAfterSymlinkDotdot) == resolvedAfterSymlinkDotdot)

@[beam_case inprocess "cli.daemon-control.lock-lifecycle"]
private def checkLockLifecycle : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "cli-lock-test"
  let lockPath := root / "lock"
  Beam.Cli.withLock lockPath do
    require "lock file should exist while lock is held" (← lockPath.pathExists)
    requireFailure "contended kernel lock timeout" "timed out after" <|
      Beam.Cli.withLockTimeout lockPath 100 do
        pure ()
  require "stable lock file should remain after release" (← lockPath.pathExists)

  Beam.Cli.withLockTimeout lockPath 100 do
    require "released kernel lock should be immediately reusable" true

  Beam.Cli.withLock lockPath do
    requireFailure "second contended kernel lock timeout" "timeout: 100 ms" <|
      Beam.Cli.withLockTimeout lockPath 100 do
        pure ()

end BeamTest.Cli.DaemonControlTest
