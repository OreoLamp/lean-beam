/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.LSP.Handle.Support
import BeamTest.LSP.Scenario.MctsProofFixture

open Lean
open BeamTest.LSP.Handle
open BeamTest.LSP.Scenario

namespace BeamTest.LSP.Scenario.SearchWorkloadReport

/- Run seeded proof-search playouts and report their observed operation counts and latencies. -/

private inductive StepOutcome where
  | ongoing (next : Beam.LSP.RunAt.Handle)
  | solved (extraHandle? : Option Beam.LSP.RunAt.Handle)

private inductive OpKind where
  | mint
  | branchSuccess
  | linearSuccess
  | failureProbe
  | release
  deriving Inhabited

private structure OpStats where
  count : Nat := 0
  totalLatencyUs : Nat := 0
  maxLatencyUs : Nat := 0
  minLatencyUs? : Option Nat := none

private structure ReportState where
  totalSteps : Nat := 0
  maxSteps : Nat := 0
  rootGoalCount : Nat := 0
  goalHistogram : Std.TreeMap Nat Nat := {}
  mintStats : OpStats := {}
  branchStats : OpStats := {}
  linearStats : OpStats := {}
  failureStats : OpStats := {}
  releaseStats : OpStats := {}

private abbrev ReportM := StateT ReportState ScenarioM

private def liftScenario (act : ScenarioM α) : ReportM α :=
  StateT.lift act

private def successTactic : String :=
  "first | constructor | exact trivial"

private def badTactic : String :=
  "exact MissingSearchReportWitness"

private def defaultPlayouts : Nat := 24

private def defaultBaseSeed : Nat := 20260311

private def OpStats.record (stats : OpStats) (latencyUs : Nat) : OpStats :=
  {
    count := stats.count + 1
    totalLatencyUs := stats.totalLatencyUs + latencyUs
    maxLatencyUs := max stats.maxLatencyUs latencyUs
    minLatencyUs? := some <| match stats.minLatencyUs? with
      | some current => min current latencyUs
      | none => latencyUs
  }

private def avgLatencyUs (stats : OpStats) : Nat :=
  if stats.count == 0 then 0 else stats.totalLatencyUs / stats.count

private def opStatsJson (stats : OpStats) : Json :=
  Json.mkObj <|
    [
      ("count", toJson stats.count),
      ("avgLatencyUs", toJson (avgLatencyUs stats)),
      ("maxLatencyUs", toJson stats.maxLatencyUs),
      ("totalLatencyUs", toJson stats.totalLatencyUs)
    ] ++
    match stats.minLatencyUs? with
    | some latency => [("minLatencyUs", toJson latency)]
    | none => []

private def recordOp (kind : OpKind) (latencyUs : Nat) : ReportM Unit := do
  modify fun state =>
    match kind with
    | .mint => { state with mintStats := state.mintStats.record latencyUs }
    | .branchSuccess => { state with branchStats := state.branchStats.record latencyUs }
    | .linearSuccess => { state with linearStats := state.linearStats.record latencyUs }
    | .failureProbe => { state with failureStats := state.failureStats.record latencyUs }
    | .release => { state with releaseStats := state.releaseStats.record latencyUs }

private def recordGoalCount (goalCount : Nat) : ReportM Unit := do
  modify fun state =>
    let seen := (state.goalHistogram.get? goalCount).getD 0
    { state with goalHistogram := state.goalHistogram.insert goalCount (seen + 1) }

private def recordPlayoutSteps (steps : Nat) : ReportM Unit := do
  modify fun state => {
    state with
    totalSteps := state.totalSteps + steps
    maxSteps := max state.maxSteps steps
  }

private def timed (kind : OpKind) (act : ReportM α) : ReportM α := do
  let startedAt ← IO.monoNanosNow
  let result ← act
  let finishedAt ← IO.monoNanosNow
  recordOp kind ((finishedAt - startedAt) / 1000)
  pure result

private def goalCountOf (label : String) (result : Beam.LSP.RunAt.Result) : ReportM Nat := do
  let some proofState := result.proofState?
    | throw <| IO.userError s!"{label}: expected proofState payload"
  let goalCount := proofState.goals.size
  recordGoalCount goalCount
  pure goalCount

private def releaseHandleTimed (doc : DocHandle) (handle : Beam.LSP.RunAt.Handle) : ReportM Unit :=
  timed .release <| liftScenario <| releaseHandle doc handle

private def runWithTimed (kind : OpKind) (doc : DocHandle) (handle : Beam.LSP.RunAt.Handle)
    (spec : RunWithSpec) : ReportM Beam.LSP.RunAt.Result :=
  timed kind <| liftScenario do
    let req ← runWithHandle doc handle spec
    awaitResponseAs req

private def runSuccessStep (doc : DocHandle) (current : Beam.LSP.RunAt.Handle) (linear : Bool) :
    ReportM StepOutcome := do
  let (kind, label) := if linear then (OpKind.linearSuccess, "linear step")
    else (OpKind.branchSuccess, "branch step")
  let result ← runWithTimed kind doc current { text := successTactic, storeHandle := true, linear }
  unless result.success do
    throw <| IO.userError s!"{label}: expected success, got {(toJson result).compress}"
  if (← goalCountOf label result) == 0 then
    return .solved result.handle?
  let some next := result.handle?
    | throw <| IO.userError s!"{label}: unfinished proof did not return a successor handle"
  pure (.ongoing next)

private def awaitFailureStep (doc : DocHandle) (current : Beam.LSP.RunAt.Handle) : ReportM Unit := do
  let result ← runWithTimed .failureProbe doc current { text := badTactic, storeHandle := true }
  if result.success then
    throw <| IO.userError "expected semantic failure from bad search probe"
  let _ ← goalCountOf "failure probe" result
  if result.handle?.isSome then
    throw <| IO.userError "failed search probe unexpectedly returned a successor handle"

private def disposeSolvedHandle? (doc : DocHandle) : Option Beam.LSP.RunAt.Handle → ReportM Unit
  | some handle =>
      releaseHandleTimed doc handle
  | none =>
      pure ()

private def mintRootHandle (doc : DocHandle) : ReportM Beam.LSP.RunAt.Handle := do
  let result : Beam.LSP.RunAt.Result ← timed .mint <| liftScenario do
    let req ← sendRunAt doc MctsProofFixture.rootProbe
    awaitResponseAs req
  let handle ← liftScenario <| requireStoredHandle "root mint" result
  let goalCount ← goalCountOf "root mint" result
  if goalCount == 0 then
    throw <| IO.userError "root mint unexpectedly solved the search proof"
  modify fun state => { state with rootGoalCount := goalCount }
  pure handle

private def runPlayout (doc : DocHandle) (root : Beam.LSP.RunAt.Handle) (seed : Nat) : ReportM Unit := do
  let mut gen := mkStdGen seed
  let branch ← runSuccessStep doc root (linear := false)
  let current ←
    match branch with
    | .ongoing next => pure next
    | .solved handle? =>
        disposeSolvedHandle? doc handle?
        throw <| IO.userError "playout branch unexpectedly solved on its first move"
  let mut current := current
  let mut steps := 1
  for _ in [:16] do
    let (probeRoll, gen') := randNat gen 0 3
    gen := gen'
    if probeRoll == 0 then
      awaitFailureStep doc current
    let (sideRoll, gen') := randNat gen 0 4
    gen := gen'
    if sideRoll == 0 then
      steps := steps + 1
      match ← runSuccessStep doc current (linear := false) with
      | .ongoing side =>
          awaitFailureStep doc side
          releaseHandleTimed doc side
      | .solved handle? =>
          disposeSolvedHandle? doc handle?
    steps := steps + 1
    match ← runSuccessStep doc current (linear := true) with
    | .ongoing next =>
        current := next
    | .solved handle? =>
        disposeSolvedHandle? doc handle?
        recordPlayoutSteps steps
        return
  throw <| IO.userError "search workload exceeded the step budget without solving the proof"

private def goalHistogramJson (hist : Std.TreeMap Nat Nat) : Json :=
  Json.arr <| (hist.toList.map fun (goals, count) =>
    Json.mkObj [("goals", toJson goals), ("count", toJson count)]
  ).toArray

private def reportJson (playouts : Nat) (baseSeed totalWallTimeUs : Nat) (state : ReportState) : Json :=
  Json.mkObj [
    ("kind", toJson ("searchWorkloadReport" : String)),
    ("fixture", toJson MctsProofFixture.path.toString),
    ("notes", toJson #[
      "Lightweight seeded workload report; useful for regression visibility, not a benchmark.",
      "Latencies are end-to-end request timings inside the local scenario harness."
    ]),
    ("playoutsRequested", toJson playouts),
    ("baseSeed", toJson baseSeed),
    ("totalWallTimeUs", toJson totalWallTimeUs),
    ("rootGoalCount", toJson state.rootGoalCount),
    ("avgStepsPerPlayout", toJson (if playouts == 0 then 0 else state.totalSteps / playouts)),
    ("maxStepsPerPlayout", toJson state.maxSteps),
    ("goalHistogram", goalHistogramJson state.goalHistogram),
    ("ops", Json.mkObj [
      ("mint", opStatsJson state.mintStats),
      ("branchSuccess", opStatsJson state.branchStats),
      ("linearSuccess", opStatsJson state.linearStats),
      ("failureProbe", opStatsJson state.failureStats),
      ("release", opStatsJson state.releaseStats)
    ])
  ]

private def parseNatArg (name : String) (arg : Option String) (fallback : Nat) : IO Nat := do
  match arg with
  | none => pure fallback
  | some text =>
      let some n := text.toNat?
        | throw <| IO.userError s!"invalid {name} '{text}'"
      pure n

def main (args : List String) : IO Unit := do
  let args := args.toArray
  let playouts ← parseNatArg "playouts" args[0]? defaultPlayouts
  let baseSeed ← parseNatArg "base seed" args[1]? defaultBaseSeed
  let startedAt ← IO.monoNanosNow
  let report ← BeamTest.LSP.Scenario.run do
    let doc ← openDoc MctsProofFixture.path
    let (_, state) ← StateT.run (m := ScenarioM) (do
      let root ← mintRootHandle doc
      for i in [:playouts] do
        runPlayout doc root (baseSeed + i)
      releaseHandleTimed doc root
    ) {}
    closeDoc doc
    let finishedAt ← IO.monoNanosNow
    pure <| reportJson playouts baseSeed ((finishedAt - startedAt) / 1000) state
  IO.println report.pretty

end BeamTest.LSP.Scenario.SearchWorkloadReport

def main := BeamTest.LSP.Scenario.SearchWorkloadReport.main
