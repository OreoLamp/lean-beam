/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/


import BeamTest.AssertTest
import BeamTest.Broker.BackendProcessTest
import BeamTest.Broker.BackendStartupTest
import BeamTest.Broker.CliDaemonTest
import BeamTest.Broker.DocumentAdmissionTest
import BeamTest.Broker.DocumentStateTest
import BeamTest.Broker.FeedbackTest
import BeamTest.Broker.HelperOutcomeTest
import BeamTest.Broker.McpAdmissionTest
import BeamTest.Broker.McpDropFailureTest
import BeamTest.Broker.McpOutputTest
import BeamTest.Broker.McpProtocolTest
import BeamTest.Broker.McpRuntimeLifetimeTest
import BeamTest.Broker.OpenDocsTest
import BeamTest.Broker.OutputTest
import BeamTest.Broker.PendingTest
import BeamTest.Broker.ProcessScopeTest
import BeamTest.Broker.PublicationClaimTest
import BeamTest.Broker.PublicationTest
import BeamTest.Broker.PureProtocolTest
import BeamTest.Broker.ReferencesTest
import BeamTest.Broker.RequestHandleTest
import BeamTest.Broker.RequestProtocolTest
import BeamTest.Broker.RequestValidationTest
import BeamTest.Broker.SaveAdmissionTest
import BeamTest.Broker.SaveImportTest
import BeamTest.Broker.SaveStreamTest
import BeamTest.Broker.SmokeTest
import BeamTest.Broker.StreamContractTest
import BeamTest.Broker.StreamDedupTest
import BeamTest.Broker.SyncConcurrencyProbe
import BeamTest.Broker.SyncResultTest
import BeamTest.Broker.TeardownTest
import BeamTest.Broker.TransportTest
import BeamTest.Broker.WorkerRecoveryTest
import BeamTest.Broker.WorkerRoutingTest
import BeamTest.Broker.WorkspaceLifecycleTest
import BeamTest.Broker.WorkspaceOutputTest
import BeamTest.Broker.WorkspaceResultTest
import BeamTest.Broker.WrapperAuthorizationTest
import BeamTest.Case
import BeamTest.Cli.ClientDoctorTest
import BeamTest.Installation.ConstructionTest
import BeamTest.Installation.LookupTest
import BeamTest.Installation.ManifestTest
import BeamTest.Installation.PruneLockTest
import BeamTest.LSP.Requests.RunAt.ProfileWireTest
import BeamTest.LSP.Requests.Todo.ScannerTest
import BeamTest.Mcp.DiscoveryTest
import BeamTest.Mcp.OperationInputTest
import BeamTest.Mcp.OptionsTest
import BeamTest.Mcp.ProtocolDecodeTest
import BeamTest.Mcp.ProtocolStateTest
import BeamTest.Mcp.RenderTest
import BeamTest.Model.AdmissionTest
import BeamTest.Model.ClosingTest
import BeamTest.Model.PublicationTest
import BeamTest.OutputEnvelopeTest
import BeamTest.OutputTest
import BeamTest.SystemContractTest
import BeamTest.SystemTimeTest
import BeamTest.TransactionTest
import BeamTest.VersionTest
import Init.System.IO
import Std.Data.HashSet.Basic

/-!
The fast runner validates case IDs and owns selection and reporting.
Case modules own their setup and assertions.
Pure checks are functions so registering a case or reading its name does not evaluate it.
-/

namespace BeamTest.FastTest

private inductive Suite where
  | pure
  | runtime
  | loopback
  | worker
  deriving BEq

private def Suite.name : Suite → String
  | .pure => "pure"
  | .runtime => "runtime"
  | .loopback => "loopback"
  | .worker => "worker"

private def Suite.all : Array Suite := #[.pure, .runtime, .loopback, .worker]

private def pureCases : Array (Case (Unit → Except String Unit)) := Array.flatten #[
  SystemTimeTest.pureCases,
  OutputTest.pureCases,
  OutputEnvelopeTest.pureCases,
  VersionTest.pureCases,
  Broker.PureProtocolTest.pureCases,
  Broker.RequestProtocolTest.pureCases,
  Broker.RequestValidationTest.pureCases,
  Broker.WorkspaceResultTest.pureCases,
  Broker.ReferencesTest.pureCases,
  LSP.Requests.RunAt.ProfileWireTest.pureCases,
  LSP.Requests.Todo.ScannerTest.pureCases,
  Mcp.OperationInputTest.pureCases,
  Mcp.DiscoveryTest.pureCases,
  Mcp.ProtocolDecodeTest.pureCases,
  Mcp.ProtocolStateTest.pureCases,
  Broker.McpAdmissionTest.pureCases,
  Mcp.OptionsTest.pureCases,
  Broker.SyncResultTest.pureCases,
  Mcp.RenderTest.pureCases,
  Model.AdmissionTest.pureCases,
  Model.PublicationTest.pureCases,
  Model.ClosingTest.pureCases,
  Broker.PendingTest.pureCases,
  Broker.FeedbackTest.pureCases,
  Broker.CliDaemonTest.pureCases,
  Installation.ConstructionTest.pureCases,
  Installation.LookupTest.pureCases,
  Installation.ManifestTest.pureCases,
  Cli.ClientDoctorTest.pureCases
]

private def runtimeCases : Array (Case (IO Unit)) := Array.flatten #[
  AssertTest.runtimeCases,
  SystemTimeTest.runtimeCases,
  Broker.StreamDedupTest.runtimeCases,
  Broker.RequestHandleTest.runtimeCases,
  Broker.WrapperAuthorizationTest.runtimeCases,
  Broker.TransportTest.runtimeCases,
  Broker.StreamContractTest.runtimeCases,
  Broker.McpProtocolTest.runtimeCases,
  Broker.McpDropFailureTest.runtimeCases,
  Broker.BackendProcessTest.runtimeCases,
  Broker.WorkspaceOutputTest.runtimeCases,
  TransactionTest.runtimeCases,
  Broker.PublicationTest.runtimeCases,
  Installation.PruneLockTest.runtimeCases,
  Broker.BackendStartupTest.runtimeCases,
  Broker.OpenDocsTest.runtimeCases,
  SystemContractTest.runtimeCases,
  Broker.ProcessScopeTest.runtimeCases,
  Broker.HelperOutcomeTest.runtimeCases,
  Broker.CliDaemonTest.runtimeCases,
  Broker.DocumentStateTest.runtimeCases,
  Broker.PendingTest.runtimeCases,
  Broker.FeedbackTest.runtimeCases,
  Cli.ClientDoctorTest.runtimeCases,
  Installation.PruneTest.runtimeCases,
  Installation.ConstructionTest.runtimeCases,
  Installation.LookupTest.runtimeCases,
  Installation.ManifestTest.runtimeCases,
  Broker.WorkspaceLifecycleTest.runtimeCases,
  Broker.PublicationClaimTest.runtimeCases,
  Broker.TeardownTest.runtimeCases,
  Broker.DocumentAdmissionTest.runtimeCases,
  Broker.McpOutputTest.runtimeCases,
  Broker.McpRuntimeLifetimeTest.runtimeCases
]

private def loopbackCases : Array (Case (IO Unit)) := Array.flatten #[
  Broker.TransportTest.loopbackCases,
  Broker.StreamContractTest.loopbackCases,
  Broker.CliDaemonTest.loopbackCases,
  Broker.OutputTest.loopbackCases
]

private def workerCases : Array (Case (IO Unit)) := Array.flatten #[
  Broker.SaveAdmissionTest.workerCases,
  Broker.McpProtocolTest.workerCases,
  Broker.SyncConcurrencyProbe.workerCases,
  Broker.SaveStreamTest.workerCases,
  Broker.WorkerRoutingTest.workerCases,
  Broker.SmokeTest.workerCases,
  Broker.WorkerRecoveryTest.workerCases,
  Broker.SaveImportTest.workerCases
]

private def casesFor : Suite → Array (Case (Unit → IO Unit))
  | .pure => pureCases.map fun test => ⟨test.id, fun () => IO.ofExcept (test.check ())⟩
  | .runtime => runtimeCases.map fun test => ⟨test.id, fun () => test.check⟩
  | .loopback => loopbackCases.map fun test => ⟨test.id, fun () => test.check⟩
  | .worker => workerCases.map fun test => ⟨test.id, fun () => test.check⟩

private def isIdWhitespace (char : Char) : Bool :=
  -- Unicode White_Space, including line separators that would break receipts.
  let code := char.toNat
  (0x09 ≤ code && code ≤ 0x0d) || (0x2000 ≤ code && code ≤ 0x200a) ||
    #[0x20, 0x85, 0xa0, 0x1680, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000].contains code

private def validateCaseIds (ids : Array String) : Except String Unit := do
  let mut seen : Std.HashSet String := {}
  for id in ids do
    if id.isEmpty then
      throw "case ID is empty"
    if id.any isIdWhitespace then
      throw s!"case ID contains whitespace: {id.quote}"
    let (found, next) := seen.containsThenInsert id
    if found then
      throw s!"duplicate case ID: {id.quote}"
    seen := next

private inductive Selection where
  | all
  | suite (suite : Suite)
  | matching (namePrefix : String)

private def Selection.includes (selection : Selection) (suite : Suite) (id : String) : Bool :=
  match selection with
  | .all => true
  | .suite selected => selected == suite
  | .matching namePrefix => namePrefix.isPrefixOf id

private def Selection.description : Selection → String
  | .all => "all suites"
  | .suite selected => s!"suite {selected.name}"
  | .matching namePrefix => s!"prefix {namePrefix.quote}"

private inductive Command where
  | list
  | run (selection : Selection)

private def parseCommand : List String → Except String Command
  | [] => .ok (.run .all)
  | ["--list"] => .ok .list
  | ["--suite", value] =>
      match Suite.all.find? (·.name == value) with
      | some suite => .ok (.run (.suite suite))
      | none => .error s!"unknown suite {value.quote}"
  | ["--filter", ""] => .error "the case prefix must be nonempty"
  | ["--filter", namePrefix] => .ok (.run (.matching namePrefix))
  | args => .error s!"invalid arguments {repr args}"

private def reject (message : String) : IO UInt32 := do
  IO.eprintln message
  let suites := String.intercalate "|" (Suite.all.toList.map (·.name))
  IO.eprintln s!"usage: beam-fast-test [--list | --suite {suites} | --filter PREFIX]"
  return 2

private def runCases (stdout : IO.FS.Stream) (suite : Suite) (cases : Array (Case (Unit → IO Unit))) :
    IO (Array String) := do
  let mut failed := #[]
  for testCase in cases do
    let label := s!"{suite.name} {testCase.id}"
    stdout.putStrLn s!"start {label}"
    -- Retain the case label in captured output even when execution aborts on a Lean panic.
    stdout.flush
    try
      testCase.check ()
    catch error =>
      IO.eprintln s!"FAIL {label}: {error}"
      failed := failed.push testCase.id
      continue
    stdout.putStrLn s!"pass {label}"
  return failed

def main (args : List String) : IO UInt32 := do
  match parseCommand args with
  | .error message => reject message
  | .ok command =>
    let suites := Suite.all.map fun suite => (suite, casesFor suite)
    let ids := suites.flatMap fun (_, cases) => cases.map (·.id)
    if let .error message := validateCaseIds ids then
      IO.eprintln message
      return 2
    let selection : Selection := match command with
      | .list => .all
      | .run selection => selection
    let selected := suites.map fun (suite, cases) =>
      (suite, cases.filter fun testCase => selection.includes suite testCase.id)
    if selected.all (fun (_, cases) => cases.isEmpty) then
      return ← reject s!"no test cases selected for {selection.description}"
    let stdout ← IO.getStdout
    match command with
    | .list =>
      for (suite, cases) in selected do
        for testCase in cases do
          stdout.putStrLn s!"{suite.name} {testCase.id}"
      return 0
    | .run _ =>
      -- Lean enables panic abort when the variable is present, including an empty value.
      if (← IO.getEnv "LEAN_ABORT_ON_PANIC").isNone then
        IO.eprintln "Set LEAN_ABORT_ON_PANIC=1 before launching beam-fast-test."
        return 2
      -- Session-opening cases place each session under their own scratch root; a session root
      -- would move it out. Pure cases open none.
      let opensSessions := selected.any fun (suite, cases) => suite != .pure && !cases.isEmpty
      if opensSessions && (← IO.getEnv "BEAM_SESSION_ROOT").isSome then
        IO.eprintln "Unset BEAM_SESSION_ROOT before launching beam-fast-test."
        return 2
      let mut failed := #[]
      try
        for (suite, cases) in selected do
          failed := failed ++ (← runCases stdout suite cases)
      finally
        Broker.SaveImportTest.cleanupSharedTemplates
      if failed.isEmpty then
        return 0
      IO.eprintln s!"Failed cases ({failed.size})"
      for id in failed do
        IO.eprintln s!"  {id}"
      return 1

end BeamTest.FastTest

def main := BeamTest.FastTest.main
