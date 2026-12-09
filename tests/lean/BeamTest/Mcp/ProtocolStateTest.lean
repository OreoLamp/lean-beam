/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Mcp.Server
import BeamTest.Assert

/-!
Literal transitions for validated MCP events. The runtime suite owns their ordering with
decoding and their application to the shared transport state.
-/

namespace BeamTest.Mcp.ProtocolStateTest

open Beam.Mcp Beam.Mcp.Server
open BeamTest.Assert.Pure

private def check [BEq α] (label : String)
    (expected : Except (Int × String) (ProtocolState × α))
    (decision : Except RpcError (ProtocolState × α)) : Except String Unit := do
  match expected, decision with
  | .ok (next, result), .ok (actualNext, actualResult) =>
      require s!"{label}: expected {repr next}, got {repr actualNext}" (next == actualNext)
      require s!"{label}: admitted request context differs" (result == actualResult)
  | .error (code, message), .error actual =>
      require s!"{label}: expected {code} {message}, got {actual.code} {actual.message}"
        (actual.code == code && actual.message == message)
  | .ok _, .error actual => throw s!"{label}: unexpectedly rejected with {actual.code} {actual.message}"
  | .error _, .ok (next, _) => throw s!"{label}: unexpectedly admitted into {repr next}"

private def awaiting : ProtocolState := .legacy { phase := .awaitingInitialized, logLevel := .debug }
private def ready : ProtocolState := .legacy { phase := .ready, logLevel := .warning }

private def modernContext : ModernRequestContext := {
  protocolVersion := "2026-07-28"
  clientCapabilities := Lean.Json.mkObj [("sampling", Lean.Json.mkObj [])]
  clientInfo? := some { name := "state-test", version := "1" }
  logLevel? := some .error
}

private def modernAfterLegacy : Int × String :=
  (-32600, "MCP transport already selected the legacy protocol family; modern traffic is not allowed")

private def legacyAfterModern : Int × String :=
  (-32600, "MCP transport already selected the modern protocol family; legacy traffic is not allowed")

def compatibility : Except String Unit := do
  for (label, state, evidence, expected) in [
      ("modern discovery leaves family undecided", ProtocolState.undecided,
        RequestProtocolEvidence.modern modernContext, Except.ok (.undecided, RequestEra.modern modernContext)),
      ("unmarked discovery leaves family undecided", .undecided, .unmarked, .ok (.undecided, .legacy)),
      ("legacy initialize evidence alone leaves family undecided", .undecided, .legacyInitialize,
        .ok (.undecided, .legacy)),
      ("legacy compatibility preserves readiness and log level", ready, .unmarked, .ok (ready, .legacy)),
      ("modern discovery remains modern", .modern, .modern modernContext, .ok (.modern, .modern modernContext)),
      ("legacy transport refuses modern evidence", awaiting, .modern modernContext, .error modernAfterLegacy),
      ("modern transport refuses legacy initialize evidence", .modern, .legacyInitialize, .error legacyAfterModern),
      ("modern transport requires request metadata", .modern, .unmarked, .error (-32602,
        "modern MCP requests require _meta.io.modelcontextprotocol/protocolVersion and _meta.io.modelcontextprotocol/clientCapabilities"))] do
    check label expected (Internal.compatibleProtocolRequest state evidence)

def operations : Except String Unit := do
  for (label, state, evidence, expected) in [
      ("first modern operation selects modern", ProtocolState.undecided,
        RequestProtocolEvidence.modern modernContext,
        Except.ok (.modern, AdmittedRequestContext.modern modernContext)),
      ("modern operation forwards its request context", .modern, .modern modernContext,
        .ok (.modern, .modern modernContext)),
      ("legacy operation before initialize is rejected", .undecided, .unmarked,
        .error (-32600, "initialize must complete before MCP operation requests")),
      ("legacy operation before notifications/initialized is rejected", awaiting, .unmarked,
        .error (-32600, "notifications/initialized is required before MCP operation requests")),
      ("ready legacy operation preserves its state", ready, .unmarked, .ok (ready, .legacy)),
      ("modern operation cannot replace the legacy family", ready, .modern modernContext, .error modernAfterLegacy)] do
    check label expected (Internal.operationProtocolRequest state evidence)

def legacyLifecycle : Except String Unit := do
  for (label, state, expected) in [
      ("initialize awaits notifications/initialized", ProtocolState.undecided, Except.ok (awaiting, ())),
      ("repeat initialize while awaiting readiness is rejected", awaiting,
        .error (-32600, "initialize has already completed")),
      ("repeat initialize after readiness is rejected", ready,
        .error (-32600, "initialize has already completed")),
      ("initialize cannot replace the modern family", .modern, .error legacyAfterModern)] do
    check label expected (Internal.initializeLegacyProtocol state)
  for (label, state, expected) in [
      ("initialized makes awaiting legacy ready and preserves its log level",
        ProtocolState.legacy { phase := .awaitingInitialized, logLevel := .warning }, ready),
      ("initialized does not select a family before initialize", .undecided, .undecided),
      ("repeat initialized preserves ready state", ready, ready),
      ("initialized leaves modern state alone", .modern, .modern)] do
    let actual := Internal.markLegacyInitialized state
    require s!"{label}: expected {repr expected}, got {repr actual}" (actual == expected)

def logLevel : Except String Unit := do
  for (label, state, level, expected) in [
      ("log level before initialize is rejected", ProtocolState.undecided, LogLevel.warning,
        Except.error (-32600, "initialize must complete before MCP logging requests")),
      ("log level changes without marking awaiting legacy ready", awaiting, .warning,
        .ok (.legacy { phase := .awaitingInitialized, logLevel := .warning }, ())),
      ("log level changes without resetting ready legacy", ready, .error,
        .ok (.legacy { phase := .ready, logLevel := .error }, ())),
      ("legacy log level cannot replace the modern family", .modern, .warning, .error legacyAfterModern)] do
    check label expected (Internal.setLegacyLogLevel level state)

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"mcp.protocol-compatibility", fun () => compatibility⟩,
  ⟨"mcp.protocol-operations", fun () => operations⟩,
  ⟨"mcp.legacy-lifecycle", fun () => legacyLifecycle⟩,
  ⟨"mcp.legacy-log-level", fun () => logLevel⟩
]

end BeamTest.Mcp.ProtocolStateTest
