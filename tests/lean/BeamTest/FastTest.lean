/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Init.System.IO
import Std.Data.HashSet.Basic
import BeamTest.Broker.PureProtocolTest
import BeamTest.Broker.RequestProtocolTest
import BeamTest.Broker.RequestValidationTest
import BeamTest.Broker.WorkspaceResultTest
import BeamTest.Broker.McpAdmissionTest
import BeamTest.Broker.ReferencesTest
import BeamTest.Broker.RequestHandleTest
import BeamTest.Broker.StreamDedupTest
import BeamTest.LSP.Requests.RunAt.ProfileWireTest
import BeamTest.LSP.Requests.Todo.ScannerTest
import BeamTest.Mcp.DiscoveryTest
import BeamTest.Mcp.OperationInputTest
import BeamTest.Mcp.OptionsTest
import BeamTest.Mcp.ProtocolDecodeTest
import BeamTest.Mcp.ProtocolStateTest
import BeamTest.OutputEnvelopeTest
import BeamTest.OutputTest
import BeamTest.SystemTimeTest
import BeamTest.VersionTest

/-!
The fast runner validates case IDs and owns selection and reporting.
Case modules own their setup and assertions.
Pure checks are functions so registering a case or reading its name does not evaluate it.
-/

namespace BeamTest.FastTest

private inductive Suite where
  | pure
  | runtime
  deriving BEq

private def Suite.name : Suite → String
  | .pure => "pure"
  | .runtime => "runtime"

private structure Case (Check : Type) where
  id : String
  check : Check

private def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"system-time.format-utc", SystemTimeTest.formatUtc⟩,
  ⟨"output.run-at", fun () => OutputTest.checkRunAtNormalization⟩,
  ⟨"output.progress", fun () => OutputTest.checkProgress⟩,
  ⟨"output.failure-evidence", fun () => OutputTest.checkProjectionFailureEvidence⟩,
  ⟨"output.scope", fun () => OutputTest.checkExplicitResultScope⟩,
  ⟨"output.sync", fun () => OutputTest.checkSyncNormalization⟩,
  ⟨"output.save-receipt", fun () => OutputTest.checkSaveReceipt⟩,
  ⟨"output.blocking-diagnostics", fun () => OutputTest.checkBlockingDiagnostics⟩,
  ⟨"output.hover", fun () => OutputTest.checkHoverContents⟩,
  ⟨"output.empty-hover", fun () => OutputTest.checkEmptyHover⟩,
  ⟨"output.definition-location", fun () => OutputTest.checkDefinitionLocation⟩,
  ⟨"output.definition-targets", fun () => OutputTest.checkDefinitionTargets⟩,
  ⟨"output.references", fun () => OutputTest.checkReferenceReceipts⟩,
  ⟨"output.multiline-goal", fun () => OutputTest.checkMultilineGoal⟩,
  ⟨"output.todo", fun () => OutputTest.checkTodoNormalization⟩,
  ⟨"output.code-action-resolve", fun () => OutputTest.checkCodeActionResolveNormalization⟩,
  ⟨"output.todo-code-actions", fun () => OutputTest.checkTodoCodeActions⟩,
  ⟨"output.broker-failure-codes", fun () => OutputTest.checkBrokerFailureCodes⟩,
  ⟨"output.save-imports-changed", fun () => OutputTest.checkSaveImportsChangedProjection⟩,
  ⟨"output.error-fallbacks", fun () => OutputTest.checkErrorProjectionFallbacks⟩,
  ⟨"output.document-change-errors", fun () => OutputTest.checkTypedErrorDataProjection⟩,
  ⟨"output.stale-sync-error", fun () => OutputTest.checkStaleSyncError⟩,
  ⟨"output.recovery-command-quoting", fun () => OutputTest.checkRecoveryCommandQuoting⟩,
  ⟨"output.sync-error-receipts", fun () => OutputTest.checkSyncErrorReceipts⟩,
  ⟨"output.committed-save-error", fun () => OutputTest.checkCommittedSaveError⟩,
  ⟨"output.worker-recovery-error", fun () => OutputTest.checkWorkerRecoveryError⟩,
  ⟨"output.helper-error-evidence", fun () => OutputTest.checkHelperErrorEvidence⟩,
  ⟨"output.opaque-operation-evidence", fun () => OutputTest.checkOpaqueOperationEvidence⟩,
  ⟨"output.unconfirmed-delivery", fun () => OutputTest.checkUnconfirmedDelivery⟩,
  ⟨"output.control-errors", fun () => OutputTest.checkControlProjectionCatalog⟩,
  ⟨"output.control-fallbacks", fun () => OutputTest.checkControlProjectionFallbacks⟩,
  ⟨"output.profile", fun () => OutputTest.checkProfileProjection⟩,
  ⟨"output.profile-timing", fun () => OutputTest.checkProfileTimingBoundaries⟩,
  ⟨"output.profile-summary", fun () => OutputTest.checkProfileSummaryReceipts⟩,
  ⟨"output.profile-labels", fun () => OutputTest.checkProfileLabelOmission⟩,
  ⟨"output.tenths", fun () => OutputTest.checkTenthsFormatting⟩,
  ⟨"cli.output-envelope", fun () => OutputEnvelopeTest.cli⟩,
  ⟨"mcp.output-envelope", fun () => OutputEnvelopeTest.mcp⟩,
  ⟨"mcp.progress-notification", fun () => OutputEnvelopeTest.mcpProgress⟩,
  ⟨"mcp.tool-status-notification", fun () => OutputEnvelopeTest.mcpToolStatus⟩,
  ⟨"mcp.setup-diagnostic-routing", fun () => OutputEnvelopeTest.mcpSetupDiagnostic⟩,
  ⟨"version.identity-json", fun () => VersionTest.identityJson⟩,
  ⟨"assert.error-code", fun () => Broker.PureProtocolTest.exactErrorAssertions⟩,
  ⟨"broker.daemon-readiness-wire", fun () => Broker.PureProtocolTest.daemonReadiness⟩,
  ⟨"broker.server-hello-wire", fun () => Broker.PureProtocolTest.serverHello⟩,
  ⟨"broker.response-wire", fun () => Broker.PureProtocolTest.responseShapeAndDecode⟩,
  ⟨"broker.stream-message-wire", fun () => Broker.PureProtocolTest.streamMessageCodec⟩,
  ⟨"broker.save-result-wire", fun () => Broker.PureProtocolTest.saveResultCodec⟩,
  ⟨"json.ordered-pretty", fun () => Broker.PureProtocolTest.orderedJsonPretty⟩,
  ⟨"broker.sync-file-result-wire", fun () => Broker.PureProtocolTest.syncFileResultCodec⟩,
  ⟨"broker.failure-conversions", fun () => Broker.PureProtocolTest.failureResponseConversions⟩,
  ⟨"broker.lake-helper-output-wire", fun () => Broker.PureProtocolTest.lakeHelperOutputCodec⟩,
  ⟨"broker.version-mismatch-data", fun () => Broker.PureProtocolTest.versionMismatchErrorData⟩,
  ⟨"broker.sync-readiness", fun () => Broker.PureProtocolTest.readinessBoundary⟩,
  ⟨"broker.recovery-step-wire", fun () => Broker.PureProtocolTest.recoveryStepCodec⟩,
  ⟨"broker.stale-direct-dependency-hints", fun () => Broker.PureProtocolTest.staleDirectDepHints⟩,
  ⟨"broker.request-encoding", fun () => Broker.RequestProtocolTest.flatRequestEncoding⟩,
  ⟨"broker.request-decoding", fun () => Broker.RequestProtocolTest.flatRequestDecoding⟩,
  ⟨"broker.request-profile-wire", fun () => Broker.RequestProtocolTest.profileCodec⟩,
  ⟨"broker.operation-routing", fun () => Broker.RequestProtocolTest.workspaceRouting⟩,
  ⟨"broker.runtime-config-binding", fun () => Broker.RequestProtocolTest.brokerConfigBoundary⟩,
  ⟨"broker.request-boundary", fun () => Broker.RequestValidationTest.requestBoundary⟩,
  ⟨"broker.request-routing-validation", fun () => Broker.RequestValidationTest.requestRoutingValidation⟩,
  ⟨"broker.workspace-init-result-wire", fun () => Broker.WorkspaceResultTest.checkInitResult⟩,
  ⟨"broker.workspace-list-result-wire", fun () => Broker.WorkspaceResultTest.checkListResult⟩,
  ⟨"broker.workspace-drop-result-wire", fun () => Broker.WorkspaceResultTest.checkDropResult⟩,
  ⟨"broker.references-ordering", fun () => Broker.ReferencesTest.ordering⟩,
  ⟨"lsp.profile-wire-codec", fun () => LSP.Requests.RunAt.ProfileWireTest.codec⟩,
  ⟨"lsp.todo-scanner", fun () => LSP.Requests.Todo.ScannerTest.literals⟩,
  ⟨"mcp.operation-wrapper", fun () => Mcp.OperationInputTest.operationWrapper⟩,
  ⟨"mcp.todo-input", fun () => Mcp.OperationInputTest.todoRanges⟩,
  ⟨"mcp.position-input", fun () => Mcp.OperationInputTest.positions⟩,
  ⟨"mcp.search-reference-input", fun () => Mcp.OperationInputTest.searchReferences⟩,
  ⟨"mcp.sync-save-close-input", fun () => Mcp.OperationInputTest.syncSaveClose⟩,
  ⟨"mcp.workspace-descriptor", fun () => Mcp.OperationInputTest.workspaceDescriptor⟩,
  ⟨"mcp.tool-names", fun () => Mcp.DiscoveryTest.toolNames⟩,
  ⟨"mcp.description-budget", fun () => Mcp.DiscoveryTest.descriptionBudget⟩,
  ⟨"mcp.schema-augmentation", fun () => Mcp.DiscoveryTest.schemaUtility⟩,
  ⟨"mcp.tools-list", fun () => Mcp.DiscoveryTest.toolsList⟩,
  ⟨"mcp.json-helpers", fun () => Mcp.ProtocolDecodeTest.jsonHelpers⟩,
  ⟨"mcp.incoming-and-ids", fun () => Mcp.ProtocolDecodeTest.incomingAndIds⟩,
  ⟨"mcp.legacy-method-params", fun () => Mcp.ProtocolDecodeTest.legacyMethods⟩,
  ⟨"mcp.modern-method-params", fun () => Mcp.ProtocolDecodeTest.modernMethods⟩,
  ⟨"mcp.tool-call-params", fun () => Mcp.ProtocolDecodeTest.toolCallParams⟩,
  ⟨"mcp.cancellation-params", fun () => Mcp.ProtocolDecodeTest.cancellationParams⟩,
  ⟨"mcp.protocol-compatibility", fun () => Mcp.ProtocolStateTest.compatibility⟩,
  ⟨"mcp.protocol-operations", fun () => Mcp.ProtocolStateTest.operations⟩,
  ⟨"mcp.legacy-lifecycle", fun () => Mcp.ProtocolStateTest.legacyLifecycle⟩,
  ⟨"mcp.legacy-log-level", fun () => Mcp.ProtocolStateTest.logLevel⟩,
  ⟨"mcp.admission-classification", fun () => Broker.McpAdmissionTest.classifications⟩,
  ⟨"mcp.admission-limit-flag", fun () => Mcp.OptionsTest.maxUnfinishedRequests⟩,
  ⟨"mcp.runtime-selection-flags", fun () => Mcp.OptionsTest.runtimeSelectionRejected⟩,
  ⟨"mcp.eviction-flags", fun () => Mcp.OptionsTest.evictionFlags⟩,
  ⟨"mcp.admission-pools", fun () => Broker.McpAdmissionTest.checkPoolPrimitives⟩
]

private def runtimeCases : Array (Case (IO Unit)) := #[
  ⟨"system-time.wall-clock", SystemTimeTest.wallClock⟩,
  ⟨"broker-stream.tracked-diagnostics", Broker.StreamDedupTest.trackedDiagnostics⟩,
  ⟨"broker-stream.run-at-setup", Broker.StreamDedupTest.runAtSetup⟩,
  ⟨"request-handle.named-cancel", Broker.RequestHandleTest.testNamedCancel⟩,
  ⟨"request-handle.success-cleanup", Broker.RequestHandleTest.testSuccessCleanup⟩,
  ⟨"request-handle.stale-replacement", Broker.RequestHandleTest.testStaleReplacement⟩,
  ⟨"request-handle.anonymous-cancel", Broker.RequestHandleTest.testAnonymousCancel⟩,
  ⟨"request-handle.callback-veto", Broker.RequestHandleTest.testCallbackVeto⟩,
  ⟨"request-handle.callback-error", Broker.RequestHandleTest.testCallbackError⟩,
  ⟨"request-handle.unrelated-workspace", Broker.RequestHandleTest.testUnrelatedWorkspace⟩,
  ⟨"request-handle.mismatched-workspace", Broker.RequestHandleTest.testMismatchedWorkspace⟩
]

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
  | ["--suite", "pure"] => .ok (.run (.suite .pure))
  | ["--suite", "runtime"] => .ok (.run (.suite .runtime))
  | ["--suite", value] => .error s!"unknown suite {value.quote}"
  | ["--filter", ""] => .error "the case prefix must be nonempty"
  | ["--filter", namePrefix] => .ok (.run (.matching namePrefix))
  | args => .error s!"invalid arguments {repr args}"

private def reject (message : String) : IO UInt32 := do
  IO.eprintln message
  IO.eprintln "usage: beam-fast-test [--list | --suite pure|runtime | --filter PREFIX]"
  return 2

private def runCases (stdout : IO.FS.Stream) (suite : Suite) (cases : Array (Case α))
    (execute : α → IO Unit) : IO (Array String) := do
  let mut failed := #[]
  for testCase in cases do
    let label := s!"{suite.name} {testCase.id}"
    stdout.putStrLn s!"start {label}"
    -- Retain the case label in captured output even when execution aborts on a Lean panic.
    stdout.flush
    try
      execute testCase.check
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
    if let .error message := validateCaseIds (pureCases.map (·.id) ++ runtimeCases.map (·.id)) then
      IO.eprintln message
      return 2
    let selection : Selection := match command with
      | .list => .all
      | .run selection => selection
    let selectedPure := pureCases.filter (fun testCase => selection.includes .pure testCase.id)
    let selectedRuntime := runtimeCases.filter (fun testCase => selection.includes .runtime testCase.id)
    if selectedPure.isEmpty && selectedRuntime.isEmpty then
      return ← reject s!"no test cases selected for {selection.description}"
    let stdout ← IO.getStdout
    match command with
    | .list =>
      for testCase in selectedPure do
        stdout.putStrLn s!"pure {testCase.id}"
      for testCase in selectedRuntime do
        stdout.putStrLn s!"runtime {testCase.id}"
      return 0
    | .run _ =>
      -- Lean enables panic abort when the variable is present, including an empty value.
      if (← IO.getEnv "LEAN_ABORT_ON_PANIC").isNone then
        IO.eprintln "Set LEAN_ABORT_ON_PANIC=1 before launching beam-fast-test."
        return 2
      let failedPure ← runCases stdout .pure selectedPure (fun check => IO.ofExcept (check ()))
      let failedRuntime ← runCases stdout .runtime selectedRuntime (fun check => check)
      let failed := failedPure ++ failedRuntime
      if failed.isEmpty then
        return 0
      IO.eprintln s!"Failed cases ({failed.size})"
      for id in failed do
        IO.eprintln s!"  {id}"
      return 1

end BeamTest.FastTest

def main := BeamTest.FastTest.main
