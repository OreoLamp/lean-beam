/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import BeamTest.LSP.Requests.Support
import BeamTest.LSP.Requests.RunAt.ProfileContractsTest
import BeamTest.LSP.Requests.RunAt.ProfileSummaryTest
import BeamTest.Assert

open Lean
open BeamTest.LSP.Scenario
open BeamTest.LSP.Requests.Support
open BeamTest.Assert (require)

namespace BeamTest.LSP.Requests.RunAt.ProfileTest

private def profileOf (result : Beam.LSP.RunAt.Result) : ScenarioM Beam.LSP.RunAt.Profile.Result := do
  let some profile := result.profile?
    | throw <| IO.userError s!"missing profile: {(toJson result).compress}"
  require "profile elapsed time must be positive" (profile.elapsedNs > 0)
  require "profile exceeded span bound" (profile.spans.size <= Beam.LSP.RunAt.Profile.maxSpans)
  require "small profile unexpectedly hit a projection bound" (!profile.truncated)
  require "summary label exceeded its output bound"
    (profile.spans.all fun span => span.label?.all (·.length <= Beam.LSP.RunAt.Profile.maxLabelChars))
  require "initial profiling threshold changed" (profile.initialThresholdMs == 1)
  for i in [:profile.spans.size] do
    let span := profile.spans[i]!
    require "span stops before it starts" (span.startNs <= span.stopNs)
    require "span exceeds execution interval"
      (span.stopNs <= profile.elapsedNs)
    if let some parent := span.parent? then
      require "span parent must precede child" (parent < i)
      require "parent crosses execution threads" (profile.spans[parent]!.thread == span.thread)
  return profile

private def hasCategory (profile : Beam.LSP.RunAt.Profile.Result) (category : String) : Bool :=
  profile.spans.any (·.category == category)

private def awaitResult (request : ReqHandle) : ScenarioM Beam.LSP.RunAt.Result :=
  awaitResponseAs request

/-- Oversubscribed profiles must preserve later costly work, deterministic ties and ancestry. -/
def checkRetention : IO Unit := do
  let forced ← IO.mkRef false
  let label := MessageData.ofLazy (fun _ => do
    forced.set true
    pure <| Dynamic.mk (m!"unused")) (fun _ => false)
  let timed := fun cls start stop children => MessageData.trace
    { cls, startTime := start, stopTime := stop } label children
  let small := (Array.range (Beam.LSP.RunAt.Profile.maxSpans + 20)).map fun i =>
    MessageData.trace {cls := `small, tag := toString i, startTime := 1.1, stopTime := 1.18} label #[]
  -- An asynchronous child's inclusive interval can outlast the enclosing scope.
  let family := timed `parent 1.1 1.12 #[timed `largeChild 1.1 1.9 #[]]
  let root := timed `body 1.0 1.95 (small.push family)
  let traces := ({} : PersistentArray TraceElem).push {ref := .missing, msg := root}
  let late := ({} : PersistentArray TraceElem).push {ref := .missing, msg := timed `Kernel 1.7 1.95 #[]}
  let result := Beam.LSP.RunAt.Profile.collect 1000000000 2000000000
    #[{tid := 1, traces}, {tid := 2, traces := late}] ""
  require "retention must respect the output cap and report omitted timed nodes"
    (result.truncated && result.spans.size == Beam.LSP.RunAt.Profile.maxSpans)
  require "late large root was starved" (result.spans.any (·.category == "Kernel"))
  let some child := result.spans.find? (·.category == "largeChild")
    | throw <| IO.userError "large child was lost"
  let some parent := child.parent? | throw <| IO.userError "ancestor closure lost parent"
  require "child was reparented incorrectly" (result.spans[parent]!.category == "parent")
  let ties := result.spans.filter (·.category == "small")
  require "equal-duration retention must follow original order"
    (ties.map (·.tag) == (Array.range ties.size).map toString)
  for i in [:result.spans.size] do
    if let some parent := result.spans[i]!.parent? then
      require "retention broke parent order or thread identity"
        (parent < i && result.spans[parent]!.thread == result.spans[i]!.thread)
  -- Phase reservation competes with longer spans, includes ancestors and prefers the first tie.
  let phase := fun tag stop => MessageData.trace
    {cls := `Elab.def.maxSharing, tag, startTime := 1.5, stopTime := stop} label #[]
  let shortFamily := timed `phaseParent 1.5 1.51
    #[phase "shorter" 1.5005, phase "first" 1.501, phase "second" 1.501]
  let phaseResult := Beam.LSP.RunAt.Profile.collect 1000000000 2000000000
    #[{tid := 1, traces := ({} : PersistentArray TraceElem).push {
      ref := .missing, msg := timed `body 1.0 1.95 (small.push shortFamily)}}] ""
  require "phase reservation must share the retained-span budget"
    (phaseResult.truncated && phaseResult.spans.size == Beam.LSP.RunAt.Profile.maxSpans)
  let phaseIndices := (Beam.LSP.RunAt.Profile.select phaseResult.spans).phases
  let some index := phaseIndices.find? (fun i => phaseResult.spans[i]!.category == "Elab.def.maxSharing")
    | throw <| IO.userError "short phase missing from phase_spans under duration pressure"
  let reserved := phaseResult.spans[index]!
  require "phase reservation must choose the largest, first equal observation" (reserved.tag == "first")
  let some parent := reserved.parent? | throw <| IO.userError "phase reservation lost ancestor"
  require "phase reservation must retain and reindex its ancestor"
    (parent < index && phaseResult.spans[parent]!.category == "phaseParent")
  let phaseTies := phaseResult.spans.filter (·.category == "small")
  require "phase reservation changed duration-fill tie order"
    (phaseTies.map (·.tag) == (Array.range phaseTies.size).map toString)
  let wide := timed `body 1.0 1.95
    (Array.replicate (Beam.LSP.RunAt.Profile.maxVisited + 1) (m!"untimed"))
  let exhausted := Beam.LSP.RunAt.Profile.collect 1000000000 2000000000
    #[{tid := 1, traces := ({} : PersistentArray TraceElem).push {ref := .missing, msg := wide}},
      {tid := 2, traces := late}] ""
  require "visit exhaustion must remain truthful after reaching late roots"
    (exhausted.truncated && exhausted.spans.any (·.category == "Kernel"))
  require "retention evaluated a lazy header" (!(← forced.get))

def checkProjection : IO Unit := do
  let forced ← IO.mkRef false
  let label := MessageData.ofLazy (fun _ => do
    forced.set true
    pure <| Dynamic.mk (m!"expensive label")) (fun _ => false)
  let child : MessageData := .trace {
    cls := `child, startTime := 1.2, stopTime := 1.4, tag := "child"
  } label #[]
  let root : MessageData := .trace {
    cls := `root, startTime := 1.1, stopTime := 1.9, tag := "root"
  } label #[child]
  let state : TraceState := { tid := 7, traces := ({} : PersistentArray TraceElem).push { ref := .missing, msg := root } }
  let profile := Beam.LSP.RunAt.Profile.collect 1000000000 2000000000 #[state] ""
  require "projection lost nested parent relation"
    (profile.spans.size == 2 && profile.spans[1]!.parent? == some 0)
  require "projection lost thread identity" (profile.spans.all (·.thread == 7))
  require "projection invented a missing source location" (profile.spans.all (·.range?.isNone))
  require "unexpected projection summary" (!profile.truncated && profile.elapsedNs == 1_000_000_000)
  require "projection evaluated a lazy trace label" (!(← forced.get))

  let wide : MessageData := .trace { cls := `root, startTime := 1.1, stopTime := 1.9 }
    label (Array.replicate (Beam.LSP.RunAt.Profile.maxSpans + 1) child)
  let bounded := Beam.LSP.RunAt.Profile.collect 1000000000 2000000000
    #[{ state with traces := ({} : PersistentArray TraceElem).push { ref := .missing, msg := wide } }] ""
  require "wide profile exceeded response budget or omitted truncation"
    (bounded.truncated && bounded.spans.size == Beam.LSP.RunAt.Profile.maxSpans)
  let deep := (List.range (Beam.LSP.RunAt.Profile.maxDepth + 1)).foldl (fun msg _ => .group msg) root
  let depthBounded := Beam.LSP.RunAt.Profile.collect 1000000000 2000000000
    #[{ state with traces := ({} : PersistentArray TraceElem).push { ref := .missing, msg := deep } }] ""
  require "deep profile did not report truncation" depthBounded.truncated
  let longLabels : MessageData := .trace {
    cls := Name.mkSimple ("".pushn 'c' 200), tag := "".pushn 't' 300
    startTime := 1.1, stopTime := 1.9
  } label #[]
  let clipped := Beam.LSP.RunAt.Profile.collect 1000000000 2000000000
    #[{ state with traces := ({} : PersistentArray TraceElem).push { ref := .missing, msg := longLabels } }] ""
  require "label clipping was not bounded and reported independently of the span budget"
    (clipped.truncated && clipped.spans.size == 1 &&
      clipped.spans[0]!.category.length == 160 && clipped.spans[0]!.tag.length == 256)
  let old : MessageData := .trace { cls := `inherited, startTime := 0.1, stopTime := 0.2 } label #[]
  let filtered := Beam.LSP.RunAt.Profile.collect 1000000000 2000000000
    #[{ state with traces := ({} : PersistentArray TraceElem).push { ref := .missing, msg := old } }] ""
  require "projection attributed pre-request work to the request" filtered.spans.isEmpty
  require "bounded projection evaluated lazy labels" (!(← forced.get))

  -- Malformed and out-of-window intervals are dropped rather than leaking into a request's
  -- profile. A dropped node must not become a parent of its children.
  let badInterval : MessageData := .trace {
    cls := `reversed, startTime := 1.8, stopTime := 1.7
  } label #[child]
  let afterStop : MessageData := .trace {
    cls := `afterStop, startTime := 2.1, stopTime := 2.2
  } label #[]
  let mixed := ({} : PersistentArray TraceElem)
    |>.push { ref := .missing, msg := badInterval }
    |>.push { ref := .missing, msg := afterStop }
    |>.push { ref := .missing, msg := root }
  let intervalFiltered := Beam.LSP.RunAt.Profile.collect 1000000000 2000000000
    #[{ state with traces := mixed }] ""
  require "projection retained an invalid interval or discarded its valid child"
    (intervalFiltered.spans.map (·.category) == #["child", "root", "child"])
  require "an excluded interval changed the surviving parent relationships"
    (intervalFiltered.spans[0]!.parent?.isNone &&
      intervalFiltered.spans[2]!.parent? == some 1)
  require "interval filtering evaluated a lazy trace label" (!(← forced.get))

  let mut manyTraces : PersistentArray TraceElem := {}
  for _ in [:Beam.LSP.RunAt.Profile.maxVisited + 1] do
    manyTraces := manyTraces.push { ref := .missing, msg := label }
  let visitBounded := Beam.LSP.RunAt.Profile.collect 1000000000 2000000000
    #[{ state with traces := manyTraces }] ""
  require "projection exceeded its visited-node budget"
    (visitBounded.truncated && visitBounded.spans.isEmpty)
  require "visited-node bounding evaluated a lazy trace label" (!(← forced.get))

  -- Heartbeat values can accidentally lie inside a wall-clock interval. Their recorded options,
  -- not those numeric bounds, determine whether they may be presented as milliseconds.
  let env ← mkEmptyEnvironment
  let wallContext : MessageDataContext := { env, mctx := {}, lctx := {}, opts := {} }
  let heartbeatContext := { wallContext with
    opts := ({} : Options).setBool `trace.profiler.useHeartbeats true }
  let wallChild := MessageData.withContext wallContext child
  let heartbeatNode := MessageData.withContext heartbeatContext <|
    .trace { cls := `heartbeat, startTime := 1.1, stopTime := 1.9 } label #[wallChild]
  let clocks := ({} : PersistentArray TraceElem)
    |>.push { ref := .missing, msg := heartbeatNode }
    |>.push { ref := .missing, msg := .withContext wallContext root }
  let clockFiltered := Beam.LSP.RunAt.Profile.collect 1000000000 2000000000
    #[{ state with traces := clocks }] ""
  require "projection interpreted heartbeat values as seconds or lost a wall-clock descendant"
    (clockFiltered.truncated && clockFiltered.spans.map (·.category) == #["child", "root", "child"])
  require "an omitted clock scope changed retained parent relationships"
    (clockFiltered.spans[0]!.parent?.isNone && clockFiltered.spans[2]!.parent? == some 1)
  require "clock filtering evaluated a lazy trace label" (!(← forced.get))

  let original : Options := ({} : Options)
    |>.setBool `trace.profiler false
    |>.set `trace.profiler.threshold (7 : Nat)
    |>.setBool `trace.profiler.useHeartbeats true
    |>.set `trace.profiler.output ("original.profiler.output" : String)
    |>.setBool `trace.profiler.serve true
    |>.set `pp.width (41 : Nat)
  let changed := (Beam.LSP.RunAt.Profile.options original).set `pp.width (72 : Nat)
  let restored := Beam.LSP.RunAt.Profile.restoreOptions original changed
  require "option restoration did not restore every profiler option"
    (!trace.profiler.get restored &&
      restored.get (α := Nat) `trace.profiler.threshold 0 == 7 &&
      restored.get (α := Bool) `trace.profiler.useHeartbeats false &&
      restored.get? (α := String) `trace.profiler.output == some "original.profiler.output" &&
      restored.get (α := Bool) `trace.profiler.serve false)
  require "option restoration discarded command option changes" (restored.get (α := Nat) `pp.width 0 == 72)

def checkProofs : ScenarioM Unit := do
  let doc ← openDoc "tests/scenario/docs/ProfileProof.lean"
  syncDoc doc
  let complete ← sendRunAt doc {
    line := 25, character := 2, text := "profile_left; profile_right; trivial", profile := true
  }
  let result ← awaitResult complete
  require "whole proof did not solve" (result.success && result.proofState?.any (·.goals.isEmpty))
  let profile ← profileOf result
  require "profile summary did not render a selected header" (profile.spans.any (·.label?.isSome))
  require "whole proof must include both tactic phases"
    (hasCategory profile "beam.profile.left" && hasCategory profile "beam.profile.right")
  require "profile should not pretty-print the trace tree" (result.traces.isEmpty)

  let multiline ← sendRunAt doc {
    line := 25, character := 2
    text := "-- a complete proof block\nprofile_left\nhave h : True ∧ True := by\n  constructor\n  · trivial\n  · trivial\nprofile_right\nexact h.1"
    profile := true
  }
  let multilineResult ← awaitResult multiline
  require "multiline proof with nested goals failed"
    (multilineResult.success && multilineResult.proofState?.any (·.goals.isEmpty))

  let failed ← sendRunAt doc {
    line := 25, character := 2, text := "profile_left; exact (0 : Nat)", profile := true,
    storeHandle := true
  }
  let failure ← awaitResult failed
  require "expected semantic proof failure with rollback" (!failure.success && failure.handle?.isNone &&
      failure.messages.any (·.severity == .error))
  require "profiled failure did not restore the original goal"
    (failure.proofState?.map (·.goals.map (·.target)) == some #["True"])
  let failureProfile ← profileOf failure
  require "failure lost execution evidence on rollback" (hasCategory failureProfile "beam.profile.left")

  let left ← sendRunAt doc {
    line := 25, character := 2, text := "profile_left; trivial", profile := true
  }
  let right ← sendRunAt doc {
    line := 25, character := 2, text := "profile_right; trivial", profile := true
  }
  let ordinary ← sendRunAt doc {
    line := 25, character := 2, text := "profile_check_off; profile_left; trivial"
  }
  let leftProfile ← profileOf (← awaitResult left)
  let rightProfile ← profileOf (← awaitResult right)
  let ordinaryResult ← awaitResult ordinary
  require "concurrent right probe leaked into left profile"
    (hasCategory leftProfile "beam.profile.left" && !hasCategory leftProfile "beam.profile.right")
  require "concurrent left probe leaked into right profile"
    (hasCategory rightProfile "beam.profile.right" && !hasCategory rightProfile "beam.profile.left")
  require "concurrent profiling attached profiler output to the ordinary request"
    (ordinaryResult.success && ordinaryResult.profile?.isNone)

  -- Exercise real tactic elaboration in a multi-step proof, in addition to synthetic timed scopes.
  let realProof ← sendRunAt doc {
    line := 25, character := 2
    text := "have h : (1 : Nat) + 1 = 2 := by decide\nhave hp : True := trivial\nexact hp"
    profile := true
  }
  let realResult ← awaitResult realProof
  require "profiled multi-tactic proof did not solve the goal"
    (realResult.success && realResult.proofState?.any (·.goals.isEmpty))
  discard <| profileOf realResult

  -- The instrumentation option must not change behavior at a term placeholder.
  let placeholderUnprofiled ← sendRunAt doc {
    line := 35, character := 10, text := "exact 1"
  }
  let placeholderProfiled ← sendRunAt doc {
    line := 35, character := 10, text := "exact 1", profile := true
  }
  let plainHoleResult ← awaitResult placeholderUnprofiled
  let profiledHoleResult ← awaitResult placeholderProfiled
  require "profiling changed the proof state selected at a term placeholder"
    (plainHoleResult.success && profiledHoleResult.success &&
      plainHoleResult.proofState?.map (·.goals.map (·.target)) ==
        profiledHoleResult.proofState?.map (·.goals.map (·.target)))
  discard <| profileOf profiledHoleResult

  let mint ← sendRunAt doc {
    line := 25, character := 2, text := "profile_left", profile := true, storeHandle := true
  }
  let minted ← awaitResult mint
  let some handle := minted.handle? | throw <| IO.userError "missing profiled proof handle"
  let failedContinuation ← runWithHandle doc handle {
    text := "profile_right; exact (0 : Nat)", profile := true, storeHandle := true
  }
  let failedResult ← awaitResult failedContinuation
  require "failed profiled continuation did not roll back"
    (!failedResult.success && failedResult.handle?.isNone &&
      failedResult.proofState?.map (·.goals.map (·.target)) == some #["True"])
  require "failed profiled continuation lost timing evidence"
    (hasCategory (← profileOf failedResult) "beam.profile.right")
  for linear in [false, true] do
    ProfileContractsTest.expectProfileRequired <| ← runWithHandle doc handle {
      text := "profile_check_off; trivial", linear }
  let next ← runWithHandle doc handle { text := "profile_right; trivial", profile := true }
  let nextProfile ← profileOf (← awaitResult next)
  require "profiled continuation reported parent work"
    (hasCategory nextProfile "beam.profile.right" && !hasCategory nextProfile "beam.profile.left")

  let plainRoot ← sendRunAt doc {
    line := 25, character := 2, text := "profile_check_off; trivial"
  }
  let plainRootResult ← awaitResult plainRoot
  require "real proof state was modified" (plainRootResult.success && plainRootResult.profile?.isNone)
  let parseFailure ← sendRunAt doc { line := 25, character := 2, text := "(", profile := true }
  let parsed ← awaitResult parseFailure
  require "parse failure must not claim execution evidence" (!parsed.success && parsed.profile?.isNone)
  closeDoc doc

def checkSourceOptions : ScenarioM Unit := do
  let doc ← openDoc "tests/scenario/docs/ProfileProof.lean"
  syncDoc doc
  for (option, value) in [
      ("trace.profiler.threshold", "1000"),
      ("trace.profiler", "false"),
      ("trace.profiler.useHeartbeats", "true")] do
    -- Exercise actual Lean option scopes on both tactic and asynchronous command producers.
    for command in [false, true] do
      let body := s!"set_option {option} {value} in\n  profile_left\nprofile_right\ntrivial"
      let text := if command then
          s!"set_option {option} {value} in\nexample : True := by profile_left; trivial"
        else body
      let result ← awaitResult <| ← sendRunAt doc {
        line := if command then 22 else 25, character := if command then 0 else 2
        text, profile := true, storeHandle := true
      }
      require s!"source option changed probe result: {option}" result.success
      let some profile := result.profile? | throw <| IO.userError "source option lost wall-clock total"
      require "source option changed initial settings or independent wall-clock total"
        (profile.elapsedNs > 0 && profile.initialThresholdMs == 1)
      require "source-suppressed or heartbeat scope was presented as wall-clock timing"
        (!hasCategory profile "beam.profile.left")
      if !command then
        require "source scope leaked into later timing" (hasCategory profile "beam.profile.right")
      let some handle := result.handle? | throw <| IO.userError "missing option-scope continuation"
      let text := if command then "profile_check_command" else "profile_check_off"
      ProfileContractsTest.expectProfileRequired <| ← runWithHandle doc handle { text }
      let continued ← awaitResult <| ← runWithHandle doc handle {
        text := if command then "#check Nat" else "profile_right"
        profile := true
      }
      require "profiled continuation was unavailable after a rejected unprofiled call"
        (continued.success && continued.profile?.isSome && continued.traces.isEmpty)
      if !command then
        require "source option suppressed the next request's profiling"
          (hasCategory (← profileOf continued) "beam.profile.right")
      releaseHandle doc handle
  closeDoc doc

def checkCommands : ScenarioM Unit := do
  let doc ← openDoc "tests/scenario/docs/ProfileProof.lean"
  syncDoc doc
  -- Re-elaborate the declaration already present in the synced file at its start position.
  -- The preceding snapshot must not include that declaration or unrelated later work.
  let existing ← sendRunAt doc {
    line := 27, character := 0
    text := "theorem existingProfiledDeclaration : True ∧ True := by\n  constructor\n  · profile_left\n    trivial\n  · profile_right\n    trivial"
    profile := true
  }
  let existingResult ← awaitResult existing
  require "profiling an existing declaration used the wrong snapshot" existingResult.success
  let existingProfile ← profileOf existingResult
  require "existing declaration omitted part of its tactic breakdown"
    (hasCategory existingProfile "beam.profile.left" && hasCategory existingProfile "beam.profile.right")
  let theoremReq ← sendRunAt doc {
    line := 22, character := 0
    text := "theorem profiledWholeTheorem : True := by\n  profile_left\n  profile_right\n  trivial"
    profile := true, storeHandle := true
  }
  let result ← awaitResult theoremReq
  require "whole theorem profiling failed" result.success
  let profile ← profileOf result
  require "whole theorem omitted asynchronous proof body"
    (hasCategory profile "beam.profile.left" && hasCategory profile "beam.profile.right")
  let some handle := result.handle? | throw <| IO.userError "missing command handle"
  let check ← runWithHandle doc handle { text := "profile_check_command" }
  ProfileContractsTest.expectProfileRequired check
  let continued ← runWithHandle doc handle {
    text := "example : True := by profile_right; trivial", profile := true
  }
  let continuationProfile ← profileOf (← awaitResult continued)
  require "command handle retained old task traces" (!hasCategory continuationProfile "beam.profile.left")
  let failed ← sendRunAt doc {
    line := 22, character := 0
    text := "theorem profiledFailedTheorem : False := by\n  profile_left\n  trivial"
    profile := true, storeHandle := true
  }
  let failure ← awaitResult failed
  require "expected failed async theorem with rollback" (!failure.success && failure.handle?.isNone)
  require "failed theorem lost async profile" (hasCategory (← profileOf failure) "beam.profile.left")
  let source ← IO.FS.readFile "tests/scenario/docs/ProfileProof.lean"
  let some (_, annotatedLine) := source.splitOn "\n" |>.zipIdx |>.find? (fun (text, _) =>
      text.startsWith "/-- Profiling includes this documentation")
    | throw <| IO.userError "missing annotated declaration start"
  let annotated ← awaitResult <| ← sendRunAt doc {
    line := annotatedLine, character := 0
    text := "/-- Profiling includes this documentation and attribute when the full command is submitted. -/\n@[simp]\ntheorem profiledAnnotatedDeclaration (n : Nat) : n + 0 = n := by\n  rfl"
    profile := true
  }
  require "profiling a documented/attributed declaration used the wrong snapshot" annotated.success
  let _ ← profileOf annotated
  closeDoc doc

def checkCancellationAndStaleness : ScenarioM Unit := do
  let doc ← openDoc "tests/scenario/docs/SlowPoll.lean"
  syncDoc doc
  let request ← sendRunAt doc { line := 28, character := 2, text := "poll_sleep_tac", profile := true }
  IO.sleep 100
  cancelReq request
  expectErrorContains request <| Json.mkObj [("code", toJson "requestCancelled")]
  let survivor ← sendRunAt doc { line := 28, character := 2, text := "custom_trivial", profile := true }
  require "cancelled profile affected the next probe" (← awaitResult survivor).success
  let theoremRequest ← sendRunAt doc {
    line := 25, character := 0
    text := "example : True := by poll_sleep_tac", profile := true
  }
  IO.sleep 100
  cancelReq theoremRequest
  expectErrorContains theoremRequest <| Json.mkObj [("code", toJson "requestCancelled")]
  let theoremSurvivor ← sendRunAt doc {
    line := 25, character := 0, text := "example : True := by trivial", profile := true
  }
  require "cancelled async profile affected the next theorem" (← awaitResult theoremSurvivor).success
  let stale ← sendRunAt doc { line := 28, character := 2, text := "poll_sleep_tac", profile := true }
  IO.sleep 100
  changeDoc doc { line := 0, character := 0, insert := "\n" }
  expectContentModified stale
  closeDoc doc

def run : ScenarioM Unit := do
  checkProjection
  checkRetention
  ProfileContractsTest.run
  ProfileSummaryTest.run
  checkProofs
  checkSourceOptions
  checkCommands
  checkCancellationAndStaleness

/-- One Lean server with the Beam plugin runs this family. -/
@[beam_case inprocess "lsp.run-at.profile" needs "lean-worker"]
def case : IO Unit := BeamTest.LSP.Scenario.run run

end BeamTest.LSP.Requests.RunAt.ProfileTest
