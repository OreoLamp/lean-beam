/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.Mcp.Options
import BeamTest.Broker.JsonAssert

open Beam.Mcp
open Beam.Mcp.Admission
open BeamTest.Broker.JsonAssert

namespace BeamTest.Broker.McpAdmissionTest

private def checkClassification : IO Unit := do
  require "drop is workspace control"
    (classify "tools/call" (some .leanDropWorkspace) == .workspaceControl)
  require "beam_version is observation" (classify "tools/call" (some .beamVersion) == .observation)
  require "ping is observation" (classify "ping" none == .observation)
  require "lean_sync is ordinary" (classify "tools/call" (some (.leanOperation .sync)) == .ordinary)
  require "an unparsed tool call is ordinary" (classify "tools/call" none == .ordinary)
  require "tools/list is ordinary" (classify "tools/list" none == .ordinary)
  require "a drop name outside tools/call is ordinary"
    (classify "tools/list" (some .leanDropWorkspace) == .ordinary)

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

private def checkLimitParsing : IO Unit := do
  require "default limit" ((parseOptions {} []).toOption.map (·.maxUnfinishedRequests) == some 32)
  for (text, value) in [("1", 1), ("2", 2), ("32", 32), ("1024", 1024), ("0007", 7)] do
    require s!"accepts {text}"
      ((parseOptions {} ["--max-unfinished-requests", text]).toOption.map
        (·.maxUnfinishedRequests) == some value)
  for text in ["0", "-1", "+3", "1025", "18446744073709551617", "3.5", "", " 4", "four"] do
    require s!"rejects {text.quote}"
      (!(parseOptions {} ["--max-unfinished-requests", text]).isOk)
  require "rejects a missing value" (!(parseOptions {} ["--max-unfinished-requests"]).isOk)
  require "rejects the equals spelling" (!(parseOptions {} ["--max-unfinished-requests=4"]).isOk)
  match parseOptions {} ["--max-unfinished-requests", "0"] with
  | .error message =>
      require "rejection names the flag and range"
        ((message.splitOn "--max-unfinished-requests expects an integer from 1 to 1024").length > 1)
  | .ok _ => throw <| IO.userError "zero limit was accepted"

def run : IO Unit := do
  checkClassification
  checkLimitParsing

end BeamTest.Broker.McpAdmissionTest
