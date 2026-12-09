/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Mcp.Options
import BeamTest.Assert

open Beam.Mcp
open Beam.Mcp.Admission
open BeamTest.Assert

namespace BeamTest.Broker.McpAdmissionTest

/-- Admission class dispatch is pure policy. Each receipt names the method/tool combination. -/
def classifications : Except String Unit := do
  for (label, method, tool?, expected) in [
      ("drop tool call", "tools/call", some ToolName.leanDropWorkspace,
        RequestClass.workspaceControl),
      ("version tool call", "tools/call", some ToolName.beamVersion,
        RequestClass.observation),
      ("ping", "ping", none, RequestClass.observation),
      ("sync tool call", "tools/call", some (ToolName.leanOperation .sync),
        RequestClass.ordinary),
      ("unparsed tool call", "tools/call", none, RequestClass.ordinary),
      ("tool discovery", "tools/list", none, RequestClass.ordinary),
      ("drop name on another method", "tools/list", some ToolName.leanDropWorkspace,
        RequestClass.ordinary)
    ] do
    Pure.require s!"{label}: request class receipt" (classify method tool? == expected)

/-- Small asymmetric capacities, so charging or reading the wrong pool changes the receipt. -/
private def limits : Limits := { ordinary := 3, controlReserve := 1, observationReserve := 2 }

/-- Ledger primitives with literal expectations. The coordinator's choice among candidates and
its release at settlement belong to `McpRuntimeLifetimeTest`. -/
def checkPoolPrimitives : Except String Unit := do
  let defaults : Limits := {}
  -- docs/MCP.md: ordinary default 32 and a 2-slot reserve each for drops and observation.
  Pure.require "default capacities are 32 ordinary and two per reserve"
    ([Pool.ordinary, .controlReserve, .observationReserve].map defaults.capacity == [32, 2, 2])
  for (cls, pools) in [
      (RequestClass.ordinary, [Pool.ordinary]),
      (.workspaceControl, [.ordinary, .controlReserve]),
      (.observation, [.ordinary, .observationReserve])] do
    Pure.require s!"{repr cls} pools in preference order" (cls.pools == pools)
  -- Each row is one below or at capacity for each pool.
  for (ledger, ordinary, control, observation) in [
      (({ ordinary := 2 } : Ledger), [Pool.ordinary], [Pool.ordinary, .controlReserve],
        [Pool.ordinary, .observationReserve]),
      ({ ordinary := 3, observationReserve := 1 }, [], [.controlReserve], [.observationReserve]),
      ({ ordinary := 2, controlReserve := 1, observationReserve := 2 }, [.ordinary], [.ordinary],
        [.ordinary]),
      ({ ordinary := 3, controlReserve := 1, observationReserve := 2 }, [], [], [])] do
    Pure.require s!"candidates for {repr ledger}"
      (ledger.candidates limits .ordinary == ordinary &&
        ledger.candidates limits .workspaceControl == control &&
        ledger.candidates limits .observation == observation)
  let ledger : Ledger := { ordinary := 1, observationReserve := 1 }
  for (pool, acquired?) in [
      (Pool.ordinary, some ({ ordinary := 2, observationReserve := 1 } : Ledger)),
      (.controlReserve, some { ordinary := 1, controlReserve := 1, observationReserve := 1 }),
      (.observationReserve, some { ordinary := 1, observationReserve := 2 })] do
    Pure.require s!"acquire {repr pool} charges only that pool"
      (ledger.acquire? limits pool == acquired?)
  let full : Ledger := { ordinary := 3, controlReserve := 1, observationReserve := 2 }
  for pool in [Pool.ordinary, .controlReserve, .observationReserve] do
    Pure.require s!"acquire {repr pool} at capacity is refused" (full.acquire? limits pool).isNone
  for (pool, released) in [
      (Pool.ordinary, ({ ordinary := 2, controlReserve := 1, observationReserve := 2 } : Ledger)),
      (.controlReserve, { ordinary := 3, observationReserve := 2 }),
      (.observationReserve, { ordinary := 3, controlReserve := 1, observationReserve := 1 })] do
    Pure.require s!"release {repr pool} returns only that pool's charge" (full.release pool == released)

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"mcp.admission-classification", fun () => classifications⟩,
  ⟨"mcp.admission-pools", fun () => checkPoolPrimitives⟩
]

end BeamTest.Broker.McpAdmissionTest
