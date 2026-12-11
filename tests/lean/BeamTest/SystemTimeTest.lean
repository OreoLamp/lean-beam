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
@[beam_case pure "system-time.format-utc"]
def formatUtc : Except String Unit := do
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

end BeamTest.SystemTimeTest
