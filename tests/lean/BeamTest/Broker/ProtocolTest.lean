/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Broker.DocumentAdmissionTest
import BeamTest.Broker.PublicationClaimTest
import BeamTest.Broker.TeardownTest
import BeamTest.Broker.WorkspaceLifecycleTest
import BeamTest.Broker.WrapperAuthorizationTest

/-! Entry point for the broker runtime contracts. Pure protocol cases run in `beam-fast-test`. -/

def main : IO Unit := do
  BeamTest.Broker.WorkspaceLifecycleTest.run
  BeamTest.Broker.PublicationClaimTest.run
  BeamTest.Broker.TeardownTest.run
  BeamTest.Broker.DocumentAdmissionTest.run
  BeamTest.Broker.WrapperAuthorizationTest.run
