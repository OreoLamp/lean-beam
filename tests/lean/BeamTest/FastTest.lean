/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/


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
  ⟨"mcp.admission-pools", fun () => Broker.McpAdmissionTest.checkPoolPrimitives⟩,
  ⟨"broker.sync-result.first-sync-projection", fun () => Broker.SyncResultTest.firstSyncProjection⟩,
  ⟨"broker.sync-result.readiness-evidence", fun () => Broker.SyncResultTest.readinessEvidence⟩,
  ⟨"broker.sync-result.effective-severity-counts", fun () => Broker.SyncResultTest.effectiveSeverityCounts⟩,
  ⟨"broker.sync-result.diagnostic-readiness-precedence", fun () => Broker.SyncResultTest.diagnosticReadinessPrecedence⟩,
  ⟨"broker.sync-result.save-blocking-projection", fun () => Broker.SyncResultTest.saveBlockingProjection⟩,
  ⟨"mcp.render.literal-text", fun () => Mcp.RenderTest.renderContracts⟩,
  ⟨"model.admission.schedules", fun () => Model.AdmissionTest.runTests⟩,
  ⟨"model.publication.schedules", fun () => Model.PublicationTest.runTests⟩,
  ⟨"model.closing.schedules", fun () => Model.ClosingTest.closeLifecycle⟩,
  ⟨"broker.pending.progress-display", fun () => Broker.PendingTest.progressDisplay⟩,
  ⟨"broker.feedback.warnings", fun () => Broker.FeedbackTest.feedbackWarnings⟩,
  ⟨"broker.feedback.input-round-trip", fun () => Broker.FeedbackTest.feedbackInputRoundTrip⟩,
  ⟨"broker.feedback.input-errors", fun () => Broker.FeedbackTest.feedbackInputErrors⟩,
  ⟨"cli.args.public-positions", fun () => Broker.CliDaemonTest.caseArgsPublicPositions⟩,
  ⟨"cli.args.sync-wait-specs", fun () => Broker.CliDaemonTest.caseArgsSyncWaitSpecs⟩,
  ⟨"cli.args.request-sealing", fun () => Broker.CliDaemonTest.caseArgsRequestSealing⟩,
  ⟨"cli.args.global-args", fun () => Broker.CliDaemonTest.caseArgsGlobalArgs⟩,
  ⟨"cli.args.argument-errors", fun () => Broker.CliDaemonTest.caseArgsArgumentErrors⟩,
  ⟨"cli.args.profile-argument-parsing", fun () => Broker.CliDaemonTest.caseArgsProfileArgumentParsing⟩,
  ⟨"cli.args.lean-operation-requests", fun () => Broker.CliDaemonTest.caseArgsLeanOperationRequests⟩,
  ⟨"cli.args.diagnostic-scope", fun () => Broker.CliDaemonTest.caseArgsDiagnosticScope⟩,
  ⟨"cli.presentation.sdk-runtime-admission", fun () => Broker.CliDaemonTest.casePresentationSdkRuntimeAdmission⟩,
  ⟨"cli.presentation.client-response", fun () => Broker.CliDaemonTest.casePresentationClientResponse⟩,
  ⟨"cli.presentation.workspace-output", fun () => Broker.CliDaemonTest.casePresentationWorkspaceOutput⟩,
  ⟨"cli.presentation.recovery-hints", fun () => Broker.CliDaemonTest.casePresentationRecoveryHints⟩,
  ⟨"cli.presentation.wait-reminders", fun () => Broker.CliDaemonTest.casePresentationWaitReminders⟩,
  ⟨"cli.presentation.stream-diagnostics", fun () => Broker.CliDaemonTest.casePresentationStreamDiagnostics⟩,
  ⟨"cli.daemon-control.config-lowering", fun () => Broker.CliDaemonTest.caseDaemonControlConfigLowering⟩,
  ⟨"cli.daemon-control.session-decisions", fun () => Broker.CliDaemonTest.caseDaemonControlSessionDecisions⟩
] ++ Installation.ConstructionTest.pureCases ++ Installation.LookupTest.pureCases ++
  Installation.ManifestTest.pureCases ++ Cli.ClientDoctorTest.pureCases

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
  ⟨"request-handle.mismatched-workspace", Broker.RequestHandleTest.testMismatchedWorkspace⟩,
  ⟨"broker.wrapper-authorization", Broker.WrapperAuthorizationTest.run⟩,
  ⟨"broker.transport.buffered-framing", Broker.TransportTest.checkBufferedFraming⟩,
  ⟨"broker.fixture.startup-evidence", Broker.StreamContractTest.checkStartupFailureEvidence⟩,
  ⟨"broker.fixture.capture-startup-evidence", Broker.StreamContractTest.checkCaptureStartupFailureEvidence⟩,
  ⟨"broker.fixture.unconfirmed-cleanup-evidence", Broker.StreamContractTest.checkUnconfirmedCleanupEvidence⟩,
  ⟨"mcp.dispatch.workspace-root", Broker.McpProtocolTest.checkWorkspaceRootValidation⟩,
  ⟨"mcp.dispatch.modern", Broker.McpProtocolTest.checkModernProtocol⟩,
  ⟨"mcp.dispatch.legacy", Broker.McpProtocolTest.checkServerBasics⟩,
  ⟨"mcp.dispatch.document-admission", Broker.McpProtocolTest.checkDocumentAdmission⟩,
  ⟨"mcp.lifetime.drop-failure", Broker.McpDropFailureTest.run⟩,
  ⟨"broker.backend-process.competing-operations", Broker.BackendProcessTest.competingOperations⟩,
  ⟨"broker.backend-process.retained-wait-failure", Broker.BackendProcessTest.retainedWaitFailure⟩,
  ⟨"broker.backend-process.termination-outcomes", Broker.BackendProcessTest.terminationOutcomes⟩,
  ⟨"broker.workspace-output.retirement", Broker.WorkspaceOutputTest.retirement⟩,
  ⟨"broker.workspace-output.readiness", Broker.WorkspaceOutputTest.readiness⟩,
  ⟨"broker.workspace-output.overflow", Broker.WorkspaceOutputTest.overflow⟩,
  ⟨"broker.workspace-output.forwarded-omission", Broker.WorkspaceOutputTest.forwardedOmission⟩,
  ⟨"broker.workspace-output.responsive-consumer", Broker.WorkspaceOutputTest.responsiveConsumer⟩,
  ⟨"broker.workspace-output.prompt-capture", Broker.WorkspaceOutputTest.promptCapture⟩,
  ⟨"broker.workspace-output.cancellation-capture", Broker.WorkspaceOutputTest.cancellationCapture⟩,
  ⟨"installation.transaction.commit", TransactionTest.commit⟩,
  ⟨"installation.transaction.abort", TransactionTest.abort⟩,
  ⟨"installation.transaction.empty", TransactionTest.empty⟩,
  ⟨"broker.publication.publication-transactions", Broker.PublicationTest.publicationTransactions⟩,
  ⟨"installation.prune-lock.successful-case", Installation.PruneLockTest.successfulCase⟩,
  ⟨"installation.prune-lock.initialization-failure-without-pid", Installation.PruneLockTest.initializationFailureWithoutPid⟩,
  ⟨"installation.prune-lock.initialization-failure-with-pid", Installation.PruneLockTest.initializationFailureWithPid⟩,
  ⟨"installation.prune-lock.contention-case", Installation.PruneLockTest.contentionCase⟩,
  ⟨"installation.prune-lock.acquisition-failure-case", Installation.PruneLockTest.acquisitionFailureCase⟩,
  ⟨"installation.prune-lock.cleanup-failure-only", Installation.PruneLockTest.cleanupFailureOnly⟩,
  ⟨"installation.prune-lock.combined-operation-and-cleanup-failure", Installation.PruneLockTest.combinedOperationAndCleanupFailure⟩,
  ⟨"broker.startup.workspace-fallback-environment", Broker.BackendStartupTest.workspaceFallbackEnvironment⟩,
  ⟨"broker.startup.compiler-mismatch", Broker.BackendStartupTest.compilerMismatch⟩,
  ⟨"broker.startup.startup-response-failure", Broker.BackendStartupTest.startupResponseFailure⟩,
  ⟨"broker.startup.startup-abrupt-exit", Broker.BackendStartupTest.startupAbruptExit⟩,
  ⟨"broker.open-docs.inactive-payload", Broker.OpenDocsTest.inactivePayload⟩,
  ⟨"broker.open-docs.doc-projection", Broker.OpenDocsTest.docProjection⟩,
  ⟨"system.exact-leaf.inspect", SystemContractTest.checkExactLeaf⟩,
  ⟨"system.exact-leaf.publication", SystemContractTest.checkPublicationSafety⟩,
  ⟨"system.exact-leaf.create-race", SystemContractTest.checkConcurrentCreation⟩,
  ⟨"system.process-scope.lifetimes", Broker.ProcessScopeTest.run⟩,
  ⟨"broker.lake-helper.outcomes", Broker.HelperOutcomeTest.run⟩,
  ⟨"cli.args.root-parsing", Broker.CliDaemonTest.caseArgsRootParsing⟩,
  ⟨"cli.args.project-root-selection", Broker.CliDaemonTest.caseArgsProjectRootSelection⟩,
  ⟨"cli.presentation.client-doctor-isolation", Broker.CliDaemonTest.casePresentationClientDoctorIsolation⟩,
  ⟨"cli.presentation.client-report-output", Broker.CliDaemonTest.casePresentationClientReportOutput⟩,
  ⟨"cli.presentation.final-response-write", Broker.CliDaemonTest.casePresentationFinalResponseWrite⟩,
  ⟨"cli.presentation.probe-failure-notes", Broker.CliDaemonTest.casePresentationProbeFailureNotes⟩,
  ⟨"cli.daemon-control.failure-context", Broker.CliDaemonTest.caseDaemonControlFailureContext⟩,
  ⟨"cli.daemon-control.unreadable-startup-log", Broker.CliDaemonTest.caseDaemonControlUnreadableStartupLog⟩,
  ⟨"cli.daemon-control.typed-failure-classification", Broker.CliDaemonTest.caseDaemonControlTypedFailureClassification⟩,
  ⟨"cli.daemon-control.typed-registry-reads", Broker.CliDaemonTest.caseDaemonControlTypedRegistryReads⟩,
  ⟨"cli.daemon-control.incident-retention", Broker.CliDaemonTest.caseDaemonControlIncidentRetention⟩,
  ⟨"cli.daemon-control.doctor-incident-lines", Broker.CliDaemonTest.caseDaemonControlDoctorIncidentLines⟩,
  ⟨"cli.daemon-control.project-doctor-report", Broker.CliDaemonTest.caseDaemonControlProjectDoctorReport⟩,
  ⟨"cli.daemon-control.absent-session-commands", Broker.CliDaemonTest.caseDaemonControlAbsentSessionCommands⟩,
  ⟨"cli.daemon-control.descriptor-remedies", Broker.CliDaemonTest.caseDaemonControlDescriptorRemedies⟩,
  ⟨"cli.daemon-control.incident-does-not-recreate-root", Broker.CliDaemonTest.caseDaemonControlIncidentDoesNotRecreateRoot⟩,
  ⟨"cli.daemon-control.path-canonicalization", Broker.CliDaemonTest.caseDaemonControlPathCanonicalization⟩,
  ⟨"cli.daemon-control.lock-lifecycle", Broker.CliDaemonTest.caseDaemonControlLockLifecycle⟩,
  ⟨"cli.stderr-capture.sink-failure", Broker.CliDaemonTest.caseStderrCaptureSinkFailure⟩,
  ⟨"cli.stderr-capture.disable-synchronization", Broker.CliDaemonTest.caseStderrCaptureDisableSynchronization⟩,
  ⟨"cli.stderr-capture.inherited-pipe", Broker.CliDaemonTest.caseStderrCaptureInheritedPipe⟩,
  ⟨"broker.document-state.worker-failure-projection", Broker.DocumentStateTest.workerFailureProjection⟩,
  ⟨"broker.document-state.worker-failure-admissions", Broker.DocumentStateTest.workerFailureAdmissions⟩,
  ⟨"broker.document-state.accepted-basis", Broker.DocumentStateTest.acceptedBasis⟩,
  ⟨"broker.document-state.position-bounds", Broker.DocumentStateTest.positionBounds⟩,
  ⟨"broker.document-state.tracked-module-name", Broker.DocumentStateTest.trackedModuleName⟩,
  ⟨"broker.document-state.record-file-progress", Broker.DocumentStateTest.recordFileProgress⟩,
  ⟨"broker.document-state.sync-file-decision-open", Broker.DocumentStateTest.syncFileDecisionOpen⟩,
  ⟨"broker.document-state.sync-file-decision-unchanged", Broker.DocumentStateTest.syncFileDecisionUnchanged⟩,
  ⟨"broker.document-state.sync-file-decision-change", Broker.DocumentStateTest.syncFileDecisionChange⟩,
  ⟨"broker.document-state.line-ending-version", Broker.DocumentStateTest.lineEndingVersion⟩,
  ⟨"broker.document-state.mark-synced-version", Broker.DocumentStateTest.markSyncedVersion⟩,
  ⟨"broker.document-state.mark-saved-version", Broker.DocumentStateTest.markSavedVersion⟩,
  ⟨"broker.document-state.save-hash-decision", Broker.DocumentStateTest.saveHashDecision⟩,
  ⟨"broker.pending.active-registry", Broker.PendingTest.activeRegistry⟩,
  ⟨"broker.pending.active-registry-close-drain", Broker.PendingTest.activeRegistryCloseDrain⟩,
  ⟨"broker.pending.pending-cancellation-identity", Broker.PendingTest.pendingCancellationIdentity⟩,
  ⟨"broker.pending.pending-store-resolve", Broker.PendingTest.pendingStoreResolve⟩,
  ⟨"broker.pending.pending-store-close", Broker.PendingTest.pendingStoreClose⟩,
  ⟨"broker.pending.pending-store-closed-admission", Broker.PendingTest.pendingStoreClosedAdmission⟩,
  ⟨"broker.pending.pending-store-close-race", Broker.PendingTest.pendingStoreCloseRace⟩,
  ⟨"broker.pending.pending-outcome-precedence", Broker.PendingTest.pendingOutcomePrecedence⟩,
  ⟨"broker.pending.pending-raw-worker-error", Broker.PendingTest.pendingRawWorkerError⟩,
  ⟨"broker.pending.pending-resolve-error", Broker.PendingTest.pendingResolveError⟩,
  ⟨"broker.pending.progress-lines", Broker.PendingTest.progressLines⟩,
  ⟨"broker.pending.progress-version-selection", Broker.PendingTest.progressVersionSelection⟩,
  ⟨"broker.pending.diagnostic-beyond-progress-range", Broker.PendingTest.diagnosticBeyondProgressRange⟩,
  ⟨"broker.pending.diagnostic-emitter-failure-isolation", Broker.PendingTest.diagnosticEmitterFailureIsolation⟩,
  ⟨"broker.pending.progress-emitter-failure-isolation", Broker.PendingTest.progressEmitterFailureIsolation⟩,
  ⟨"broker.pending.progress-scope-routing", Broker.PendingTest.progressScopeRouting⟩,
  ⟨"broker.feedback.rendering", Broker.FeedbackTest.feedbackRendering⟩,
  ⟨"broker.feedback.confidential-output", Broker.FeedbackTest.feedbackConfidentialOutput⟩,
  ⟨"broker.feedback.bundle-write", Broker.FeedbackTest.feedbackBundleWrite⟩,
  ⟨"broker.feedback.evidence-path-boundary", Broker.FeedbackTest.feedbackEvidencePathBoundary⟩,
  ⟨"broker.feedback.confidential-directory-bundle", Broker.FeedbackTest.feedbackConfidentialDirectoryBundle⟩,
  ⟨"broker.feedback.confidential-zip-bundle", Broker.FeedbackTest.feedbackConfidentialZipBundle⟩,
  ⟨"broker.feedback.zip-bundle-round-trip", Broker.FeedbackTest.feedbackZipBundleRoundTrip⟩,
  ⟨"broker.feedback.unredacted-bundle-paths", Broker.FeedbackTest.feedbackUnredactedBundlePaths⟩
] ++ Cli.ClientDoctorTest.runtimeCases ++ Installation.PruneTest.cases ++ Installation.ConstructionTest.runtimeCases ++ Installation.LookupTest.runtimeCases ++
  Installation.ManifestTest.runtimeCases ++ Broker.WorkspaceLifecycleTest.cases ++ Broker.PublicationClaimTest.cases ++
  Broker.TeardownTest.cases ++ Broker.DocumentAdmissionTest.cases ++
  Broker.McpOutputTest.cases ++ Broker.McpRuntimeLifetimeTest.cases ++
  (if System.Platform.isWindows then #[] else #[
    ⟨"system.exact-leaf.foreign-owner", SystemContractTest.checkForeignOwner⟩
  ])

private def loopbackCases : Array (Case (IO Unit)) := #[
  ⟨"broker.transport.tcp-stops", Broker.TransportTest.checkBufferedTcpStops⟩,
  ⟨"broker.daemon.request-rejection", Broker.StreamContractTest.checkRequestRejection⟩,
  ⟨"broker.daemon.generation", Broker.StreamContractTest.checkGeneration⟩,
  ⟨"broker.daemon.shutdown-acknowledgement", Broker.StreamContractTest.checkShutdownAcknowledgement⟩,
  ⟨"broker.daemon.shutdown-after-reset", Broker.StreamContractTest.checkShutdownAfterReset⟩,
  ⟨"broker.daemon.oversized-delivery", Broker.StreamContractTest.checkOversizedDelivery⟩,
  ⟨"broker.daemon.live-stream", Broker.StreamContractTest.checkDaemonStream⟩,
  ⟨"cli.daemon-control.serve-does-not-probe", Broker.CliDaemonTest.caseDaemonControlServeDoesNotProbe⟩,
  ⟨"cli.daemon-control.unconfirmed-shutdown", Broker.CliDaemonTest.caseDaemonControlUnconfirmedShutdown⟩,
  ⟨"cli.daemon-control.wrong-root-endpoint", Broker.CliDaemonTest.caseDaemonControlWrongRootEndpoint⟩,
  ⟨"cli.daemon-control.recovery-generation-recheck", Broker.CliDaemonTest.caseDaemonControlRecoveryGenerationRecheck⟩,
  ⟨"cli.broker-client.request-delivery-evidence", Broker.CliDaemonTest.caseBrokerClientRequestDeliveryEvidence⟩,
  ⟨"cli.broker-client.silent-endpoint-probe-timeout", Broker.CliDaemonTest.caseBrokerClientSilentEndpointProbeTimeout⟩,
  ⟨"cli.broker-client.silent-shutdown-timeout", Broker.CliDaemonTest.caseBrokerClientSilentShutdownTimeout⟩,
  ⟨"cli.broker-client.plain-task-cancellation", Broker.CliDaemonTest.caseBrokerClientPlainTaskCancellation⟩,
  ⟨"cli.broker-client.send-interruption", Broker.CliDaemonTest.caseBrokerClientSendInterruption⟩,
  ⟨"cli.broker-client.wrong-greeting", Broker.CliDaemonTest.caseBrokerClientWrongGreeting⟩,
  ⟨"cli.broker-client.connection-closed-incident", Broker.CliDaemonTest.caseBrokerClientConnectionClosedIncident⟩
] ++ Broker.OutputTest.cases

private def workerCases : Array (Case (IO Unit)) := #[
  ⟨"broker.save-verdict.nonmodule", Broker.SaveAdmissionTest.checkStandaloneSaveRefusal⟩,
  ⟨"broker.save-verdict.stale-barrier", Broker.SaveAdmissionTest.checkStaleBarrier⟩,
  ⟨"broker.save-verdict.stale-trace", Broker.SaveAdmissionTest.checkStaleSaveTrace⟩,
  ⟨"mcp.dispatch.runtime-admission", Broker.McpProtocolTest.checkRuntimeAdmissionPolicy⟩,
  ⟨"mcp.dispatch.idempotent-lifecycle", Broker.McpProtocolTest.checkIdempotentLifecycleTools⟩,
  ⟨"mcp.dispatch.diagnostic-logs", Broker.McpProtocolTest.checkDiagnosticLogForwarding⟩,
  ⟨"mcp.dispatch.compact", Broker.McpProtocolTest.checkCompactDispatch⟩,
  ⟨"mcp.dispatch.eviction", Broker.McpProtocolTest.checkEvictionPolicy⟩,
  ⟨"broker.lean.independent-sync-overlap", Broker.SyncConcurrencyProbe.independentSyncOverlap⟩,
  ⟨"broker.lean.independent-hover-overlap", Broker.SyncConcurrencyProbe.independentHoverOverlap⟩,
  ⟨"broker.lean.same-file-supersession", Broker.SyncConcurrencyProbe.sameFileSupersession⟩,
  ⟨"broker.lean.backend-restart", Broker.SyncConcurrencyProbe.backendRestart⟩,
  ⟨"broker.lean.active-cancellation-settles", Broker.SyncConcurrencyProbe.activeCancellationSettles⟩,
  ⟨"broker.save-verdict.crlf-sync-save-replay", Broker.SaveStreamTest.crlfSyncSaveReplay⟩,
  ⟨"broker.save-verdict.unsupported-setup-sync-verdict", Broker.SaveStreamTest.unsupportedSetupSyncVerdict⟩,
  ⟨"broker.save-verdict.diagnostic-save-verdict", Broker.SaveStreamTest.diagnosticSaveVerdict⟩,
  ⟨"broker.save-verdict.deferred-lake-option", Broker.SaveStreamTest.deferredSaveLakeOption⟩,
  ⟨"broker.save-verdict.deferred-scoped-option", Broker.SaveStreamTest.deferredSaveScopedOption⟩,
  ⟨"broker.lean.workspace-drop-worker-isolation", Broker.WorkerRoutingTest.realWorkspaceDropStopsOnlyItsWorker⟩,
  ⟨"broker.lean.request-version-routing", Broker.WorkerRoutingTest.versionedBrokerRequestSurface⟩,
  ⟨"broker.lean.handle-routing", Broker.WorkerRoutingTest.runAtRunWithReleaseRoutesHandle⟩,
  ⟨"broker.lean.error-only-sync", Broker.SmokeTest.errorOnlySync⟩,
  ⟨"broker.lean.guard-msgs-captures-stderr", Broker.SmokeTest.guardMsgsCapturesStderr⟩,
  ⟨"broker.lean.warning-only-sync", Broker.SmokeTest.warningOnlySync⟩,
  ⟨"broker.lean.interactive-only-diagnostic", Broker.SmokeTest.interactiveOnlyDiagnostic⟩,
  ⟨"broker.lean.reported-only-diagnostic", Broker.SmokeTest.reportedOnlyDiagnostic⟩,
  ⟨"broker.lean.todo-then-sync-diagnostic-summary", Broker.SmokeTest.todoThenSyncDiagnosticSummary⟩,
  ⟨"broker.lean.update-and-reject-stale-version", Broker.SmokeTest.updateAndRejectStaleVersion⟩,
  ⟨"broker.lean.todo-resolve-and-reject-stale", Broker.SmokeTest.todoResolveAndRejectStale⟩,
  ⟨"broker.lean.references-after-update", Broker.SmokeTest.referencesAfterUpdate⟩,
  ⟨"broker.lean.search-stamps-version-and-honors-limit", Broker.SmokeTest.searchStampsVersionAndHonorsLimit⟩
] ++ Broker.WorkerRecoveryTest.cases ++ Broker.SaveImportTest.cases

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
      -- Cases place each session under their own scratch root; a session root would move it out.
      if (← IO.getEnv "BEAM_SESSION_ROOT").isSome then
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
