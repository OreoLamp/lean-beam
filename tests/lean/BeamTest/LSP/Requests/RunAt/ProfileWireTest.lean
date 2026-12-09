/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.LSP.RunAt.Profile
import BeamTest.Assert

/-! Worker profile JSON preserves integer endpoints, parent links, and available labels. -/

open Lean Lean.Json
open BeamTest.Assert.Pure

namespace BeamTest.LSP.Requests.RunAt.ProfileWireTest

def codec : Except String Unit := do
  let wire := json% {
    elapsedNs: 55000000, initialThresholdMs: 1, truncated: false, spans: [
      {thread: "7", category: "step", tag: "", startNs: 237, stopNs: 49950000, label: "outer"},
      {parent: 0, thread: "7", category: "step", tag: "", startNs: 374, stopNs: 49950000}
    ]
  }
  let result : Beam.LSP.RunAt.Profile.Result := {
    elapsedNs := 55_000_000, spans := #[
      {thread := 7, category := "step", tag := "", startNs := 237, stopNs := 49_950_000, label? := some "outer"},
      {parent? := some 0, thread := 7, category := "step", tag := "", startNs := 374, stopNs := 49_950_000}
    ]
  }
  requireJsonEq "profile worker encoder retains exact nanoseconds" (toJson result) wire
  let decoded ← fromJson? (α := Beam.LSP.RunAt.Profile.Result) wire
  require "worker profile header is preserved"
    (decoded.elapsedNs == 55_000_000 && decoded.initialThresholdMs == 1 && !decoded.truncated)
  let #[outer, child] := decoded.spans | throw "expected two decoded worker spans"
  require "worker endpoints/parents/labels survive decoding"
    (outer.startNs == 237 && child.startNs == 374 && outer.stopNs == 49_950_000 && child.stopNs == 49_950_000 &&
      outer.parent?.isNone && child.parent? == some 0 && outer.label? == some "outer" && child.label?.isNone)

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"lsp.profile-wire-codec", fun () => codec⟩
]

end BeamTest.LSP.Requests.RunAt.ProfileWireTest
