/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Daemon.Registry
import BeamTest.Assert
import BeamTest.ExactLeafFixture

open BeamTest.ExactLeafFixture

namespace BeamTest.Daemon.RegistryTest

/-- The session registry reads and mutates only a regular, unlinked leaf. -/
@[beam_case inprocess "daemon.registry.exact-leaf" needs "symlinks"]
def exactLeaf : IO Unit := BeamTest.Fixture.withScratchDir fun root => do
  create root
  let missing := root / "absent"
  match ← Beam.Daemon.readRegistryAt missing with
  | .absent => pure ()
  | _ => throw <| IO.userError "missing registry did not remain absent"
  rejectedAs missingEntry (Beam.Daemon.requireRegularRegistryLeaf missing)
    "missing registry mutation lost its typed absence error"
  for name in linkedLeaves do
    match ← Beam.Daemon.readRegistryAt (root / name) with
    | .invalid (.unsafeLeaf _) => pure ()
    | _ => throw <| IO.userError s!"registry admission followed a link: {name}"
    rejectedAs userError (Beam.Daemon.requireRegularRegistryLeaf (root / name))
      s!"registry mutation admitted a linked leaf: {name}"

end BeamTest.Daemon.RegistryTest
