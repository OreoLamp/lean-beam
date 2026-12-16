/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Cases

/-!
`beam-test-engine` collects the cases its imports register (see `BeamTest.Case`), selects them by
level, needs, IDs and platform, runs them sorted by ID, and reports one record per case.

```
beam-test-engine --list [--json]
beam-test-engine [--level L,...] [--needs NEED,...] [--cases FILE | --filter SUBSTRING]
                 [--unavailable JSON] [--scratch DIR] [--sdk DIR] [--report FILE]
```

`--cases` selects exactly the IDs FILE lists, one per line; an ID no case has is an error. `beam-test`
passes it after evaluating its `-k` expression. `--filter` selects IDs containing SUBSTRING, for direct
use (and the legacy maintainer drivers until T1-5).

`--needs` selects only cases whose needs are among those given (`--needs ''`: cases without needs).
`--unavailable` maps each unavailable need to why, as a JSON object; a case that needs one is a
`host-skip` with that reason.
`--scratch` names an existing directory that non-pure cases allocate their scratch under; it is
required when such a case is selected, and whoever passes it removes it. `--sdk` names the Lean
SDK whose `lean` and `lake` cases start (`beam-test` passes the SDK it admitted and built with);
without it, they are the ones Elan selects for the checkout.

A record's outcome is `pass`, `fail`, `host-skip` (a declared need is unavailable) or `known-bug`
(a case marked `bug` failed with the text its marker expects; one that passes, or fails
otherwise, is a `fail`). Before a case runs, the report
gets a `started` record for it, so a reader can name the case an engine that stopped (a deadline,
a crash or a panic) was running. The exit status is nonzero
only for failures: whether host skips are acceptable is the caller's decision.
-/

namespace BeamTest.Engine

open Lean

private def isIdWhitespace (char : Char) : Bool :=
  -- Unicode White_Space, including line separators that would break records.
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

structure Options where
  list : Bool := false
  json : Bool := false
  levels? : Option (Array Level) := none
  /-- Select only cases whose needs are among these. -/
  needs? : Option (Array String) := none
  filter? : Option String := none
  casesFile? : Option System.FilePath := none
  /-- Unavailable needs, each with why. -/
  unavailable : Array (String × String) := #[]
  scratch? : Option System.FilePath := none
  sdk? : Option System.FilePath := none
  report? : Option System.FilePath := none

private def splitList (value : String) : Array String :=
  (value.splitOn ",").toArray.filter (!·.isEmpty)

private def parseOptions : Options → List String → Except String Options
  | options, [] => .ok options
  | options, "--list" :: rest => parseOptions { options with list := true } rest
  | options, "--json" :: rest => parseOptions { options with json := true } rest
  | options, "--level" :: value :: rest => do
      let levels ← (splitList value).mapM fun name =>
        match Level.ofName? name with
        | some level => .ok level
        | none => .error s!"unknown level {name.quote}"
      if levels.isEmpty then throw "--level needs at least one level"
      parseOptions { options with levels? := some levels } rest
  | options, "--needs" :: value :: rest =>
      parseOptions { options with needs? := some (splitList value) } rest
  | options, "--filter" :: value :: rest =>
      if value.isEmpty then .error "--filter needs a nonempty substring"
      else parseOptions { options with filter? := some value } rest
  | options, "--cases" :: value :: rest =>
      parseOptions { options with casesFile? := some value } rest
  | options, "--unavailable" :: value :: rest => do
      let fields ← (Json.parse value >>= (·.getObj?)).mapError (s!"--unavailable takes a JSON object: {·}")
      let unavailable ← fields.toArray.mapM fun (need, reason) => do
        let reason ← reason.getStr?.mapError fun _ => s!"--unavailable: the reason for {need.quote} is not a string"
        pure (need, reason)
      parseOptions { options with unavailable } rest
  | options, "--scratch" :: value :: rest =>
      parseOptions { options with scratch? := some value } rest
  | options, "--sdk" :: value :: rest =>
      parseOptions { options with sdk? := some value } rest
  | options, "--report" :: value :: rest =>
      parseOptions { options with report? := some value } rest
  | _, arg :: _ => .error s!"invalid argument {arg.quote}"

private def usage : String :=
  "usage: beam-test-engine --list [--json]\n" ++
  "       beam-test-engine [--level L,...] [--needs NEED,...] [--cases FILE | --filter SUBSTRING]\n" ++
  "                        [--unavailable JSON] [--scratch DIR] [--sdk DIR] [--report FILE]"

private def selected (options : Options) (ids? : Option (Std.HashSet String)) (case : Runnable) : Bool :=
  case.facts.runsHere &&
  (ids?.map (·.contains case.id) |>.getD true) &&
  (options.levels?.map (·.contains case.facts.level) |>.getD true) &&
  (options.needs?.map (fun allowed => case.facts.needs.all allowed.contains) |>.getD true) &&
  (options.filter?.map (case.id.contains ·) |>.getD true)

private def describe (case : Runnable) : Json :=
  let fields : List (String × Json) := [
    ("engine", toJson "lean"), ("id", toJson case.id), ("level", toJson case.facts.level.name),
    ("needs", toJson case.facts.needs)]
  Json.mkObj <| fields ++ (case.facts.bug?.map fun (bug, _) => [("bug", toJson bug)]).getD []

/-- The outcome of one case, with its detail. -/
private def outcome (options : Options) (case : Runnable) : IO (String × String) := do
  if let some (need, reason) := options.unavailable.find? (case.facts.needs.contains ·.1) then
    return ("host-skip", s!"{need}: {reason}")
  runningCase.set (some case.facts)
  let result ← (case.run ()).toBaseIO
  runningCase.set none
  match result, case.facts.bug? with
  | .ok (), none => pure ("pass", "")
  | .ok (), some (bug, _) => pure ("fail", s!"{bug} no longer reproduces; remove the `bug` marker")
  | .error error, bug? =>
    let message := error.toString
    if message.startsWith hostSkipPrefix then
      let skip := (message.drop hostSkipPrefix.length).toString
      let need := (skip.splitOn ": ").headD ""
      if case.facts.needs.contains need then
        return ("host-skip", skip)
      return ("fail", s!"host skip names need {need.quote}, which the case does not declare: {skip}")
    match bug? with
    | some (bug, expected) =>
      if message.contains expected then pure ("known-bug", s!"{bug}: {message}")
      else pure ("fail", s!"{bug} expects a failure containing {expected.quote}; got: {message}")
    | none => pure ("fail", message)

def run (options : Options) (cases : Array Runnable) : IO UInt32 := do
  -- Lean enables panic abort when the variable is present, including an empty value.
  if (← IO.getEnv "LEAN_ABORT_ON_PANIC").isNone then
    IO.eprintln "Set LEAN_ABORT_ON_PANIC=1 before launching beam-test-engine."
    return 2
  -- Session-opening cases place each session under their own scratch root; a session root
  -- would move it out. Pure cases open none.
  if cases.any (·.facts.level != .pure) then
    if (← IO.getEnv "BEAM_SESSION_ROOT").isSome then
      IO.eprintln "Unset BEAM_SESSION_ROOT before running non-pure cases."
      return 2
    let some scratch := options.scratch?
      | IO.eprintln "Pass --scratch DIR, an existing directory you remove, to run non-pure cases."
        return 2
    unless ← scratch.isDir do
      IO.eprintln s!"--scratch {scratch} is not an existing directory."
      return 2
    Fixture.scratchRoot.set (some (← IO.FS.realPath scratch))
  if let some sdk := options.sdk? then
    unless ← (sdk / "bin").isDir do
      IO.eprintln s!"--sdk {sdk} is not a Lean SDK directory (no bin/)."
      return 2
    Fixture.sdkRoot.set (some (← IO.FS.realPath sdk))
  let report? ← options.report?.mapM fun path => IO.FS.Handle.mk path .write
  let stdout ← IO.getStdout
  let mut failed := #[]
  for case in cases do
    -- The label survives in captured output even when a Lean panic aborts the case.
    stdout.putStrLn s!"start {case.id}"
    stdout.flush
    if let some report := report? then
      report.putStrLn ((describe case).mergeObj (Json.mkObj [("outcome", toJson "started")])).compress
      report.flush
    let start ← IO.monoMsNow
    let (result, detail) ← outcome options case
    let ms := (← IO.monoMsNow) - start
    if result == "fail" then failed := failed.push case.id
    stdout.putStrLn s!"{result} {case.id}{if detail.isEmpty then "" else s!": {detail}"}"
    if let some report := report? then
      let record := (describe case).mergeObj <| Json.mkObj
        [("outcome", toJson result), ("detail", toJson detail), ("ms", toJson ms)]
      report.putStrLn record.compress
      report.flush
  if failed.isEmpty then
    return 0
  IO.eprintln s!"Failed cases ({failed.size})"
  for id in failed do
    IO.eprintln s!"  {id}"
  return 1

def main (args : List String) : IO UInt32 := do
  let options ← match parseOptions {} args with
    | .ok options => pure options
    | .error message =>
      IO.eprintln message
      IO.eprintln usage
      return 2
  let cases := (← beam_cases%.mapM id).flatten.qsort (·.id < ·.id)
  if let .error message := validateCaseIds (cases.map (·.id)) then
    IO.eprintln message
    return 2
  if options.casesFile?.isSome && options.filter?.isSome then
    IO.eprintln "--cases and --filter are exclusive"
    return 2
  let ids? ← options.casesFile?.mapM fun file => do
    let ids := (← IO.FS.lines file).filter (!·.isEmpty)
    pure (Std.HashSet.ofArray ids)
  if let some ids := ids? then
    let known := Std.HashSet.ofArray (cases.map (·.id))
    if let some unknown := ids.toArray.qsort (· < ·) |>.find? (!known.contains ·) then
      IO.eprintln s!"--cases names no case: {unknown}"
      return 2
  let chosen := cases.filter (selected options ids?)
  let stdout ← IO.getStdout
  if options.list then
    for case in chosen do
      if options.json then
        stdout.putStrLn (describe case).compress
      else
        stdout.putStrLn s!"{case.facts.level.name} {case.id}"
    return 0
  if chosen.isEmpty then
    stdout.putStrLn "no cases selected"
    return 0
  run options chosen

end BeamTest.Engine

def main := BeamTest.Engine.main
