/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.Version
import BeamTest.Broker.JsonAssert

/-! Structured version identity as collected by CLI feedback. -/

open Lean
open BeamTest.Broker.JsonAssert.Pure

namespace BeamTest.VersionTest

def identityJson : Except String Unit := do
  let cases : Array (String × Beam.Version.Identity × Json) := #[
    ("source without runtime evidence",
      {name := "source-fixture", version := "fixture-version"},
      json% {name: "source-fixture", version: "fixture-version"}),
    ("current installed runtime",
      {name := "installed-fixture", version := "fixture-version", runtimeCurrent? := some true},
      json% {name: "installed-fixture", version: "fixture-version", runtime_current: true}),
    ("noncurrent installed runtime",
      {name := "installed-fixture", version := "fixture-version", runtimeCurrent? := some false},
      json% {name: "installed-fixture", version: "fixture-version", runtime_current: false}),
    ("failed runtime inspection",
      {name := "installed-fixture", version := "fixture-version", runtimeError? := some "invalid install manifest"},
      json% {name: "installed-fixture", version: "fixture-version", runtime_error: "invalid install manifest"})
  ]
  for (label, identity, expected) in cases do
    requireJsonEq label identity.asJson expected

end BeamTest.VersionTest
