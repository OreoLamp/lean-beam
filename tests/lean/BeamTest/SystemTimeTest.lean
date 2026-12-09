/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.System

open Std.Time

namespace BeamTest.SystemTimeTest

/-- Pure formatting contract, kept as a function so importing this module does not run it. -/
def formatUtc : Unit → Except String Unit
  | () => do
    let cases : List (String × Timestamp × String) := [
      ("epoch", .ofSecondsSinceUnixEpoch 0, "1970-01-01T00:00:00Z"),
      ("before-epoch", .ofSecondsSinceUnixEpoch (-1), "1969-12-31T23:59:59Z"),
      ("leap-day-fraction-floor", .ofNanosecondsSinceUnixEpoch 1709251199123456789,
        "2024-02-29T23:59:59Z"),
      ("next-day-rollover", .ofSecondsSinceUnixEpoch 1709251200, "2024-03-01T00:00:00Z")
    ]
    for (name, timestamp, expected) in cases do
      let actual := Beam.formatUtcTimestamp timestamp
      unless actual == expected do
        throw s!"{name}: expected {expected}, got {actual}"

/-- Compare the production UTC spelling with an independently sampled wall-clock interval. -/
def wallClock : IO Unit := do
  let before ← Timestamp.now
  let text ← Beam.utcTimestamp
  let after ← Timestamp.now
  unless before ≤ after do
    throw <| IO.userError "wall-clock prerequisite failed: realtime moved backwards while sampling"
  unless text.length == 20 && text.endsWith "Z" do
    throw <| IO.userError s!"expected a second-precision UTC timestamp ending in Z, got {text}"
  let parsed ← IO.ofExcept <| (Formats.iso8601.parse text).mapError fun err =>
    s!"expected a valid UTC timestamp, got {text}: {err}"
  let actualSeconds := parsed.timestamp.val.toSeconds
  unless before.val.toSeconds ≤ actualSeconds && actualSeconds ≤ after.val.toSeconds do
    throw <| IO.userError
      s!"UTC timestamp is outside the independently sampled wall-clock interval: {text}"

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"system-time.format-utc", formatUtc⟩
]

def runtimeCases : Array (Case (IO Unit)) := #[
  ⟨"system-time.wall-clock", wallClock⟩
]

end BeamTest.SystemTimeTest
