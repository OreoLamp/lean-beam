/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Broker.DocumentState
import BeamTest.Assert

namespace BeamTest.Broker.DocumentFixture

/-- Reach a requested fixture version through acceptance, ending at the supplied snapshot. -/
def accepted (snapshot : Beam.Broker.DocumentState.FileSnapshot) (version : Nat := 1) :
    Except String Beam.Broker.DocState := do
  let uri := "file:///fixture.lean"
  let mut docs := {}
  for i in [:version] do
    let next := {
      snapshot with
      rawSourceHash := snapshot.rawSourceHash + (version - i - 1).toUInt64
      readSeq := i + 1
    }
    docs := (Beam.Broker.DocumentState.syncFileDecision docs uri next).docs
  BeamTest.Assert.Pure.requireSome s!"fixture state at version {version}" (docs.get? uri)

/-- Capture one real regular-file read, then hold only its return; later reads remain independent. -/
def heldSourceRead (path : System.FilePath) :
    IO ((System.FilePath → IO ByteArray) × Task (Option Unit) × IO Unit) := do
  let path ← Beam.resolveExistingPath path
  let armed ← Std.Mutex.new true
  let entered ← IO.Promise.new
  let released ← IO.Promise.new
  let readSource := fun selected => do
    let bytes ← IO.FS.readBinFile selected
    let hold ← armed.atomically do
      let active ← get
      let hold := active && Beam.sameCanonicalPath selected path
      if hold then set false
      pure hold
    if hold then
      entered.resolve ()
      discard <| IO.wait released.result?
    pure bytes
  pure (readSource, entered.result?, do released.resolve ())

end BeamTest.Broker.DocumentFixture
