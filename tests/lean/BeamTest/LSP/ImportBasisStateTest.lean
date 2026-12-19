/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.LSP.ImportBasis
import BeamTest.Case
import BeamTest.Fixture

open Lean
open Beam.LSP.ImportBasis

/-!
Worker-local import basis transitions that a live worker cannot be made to hit on demand: a
capture that fails, or misses a module's trace, must still decide its environment's basis.
-/

namespace BeamTest.LSP.ImportBasisStateTest

private def requireStatus (label : String) (expected : Status) (result : CheckResult) : IO Unit := do
  unless result.status == expected do
    throw <| IO.userError s!"{label}: expected {(toJson expected).compress}, got {(toJson result).compress}"

/-- A failed capture stays unknown; a later capture of the same environment cannot make it current. -/
@[beam_case inprocess "lsp.import-basis.failed-capture-stays-unknown"]
def checkFailedCaptureKeepsEnvironmentUnknown : IO Unit := do
  let env ← mkEmptyEnvironment
  Internal.captureFailing env 5
  requireStatus "failed capture" .unknown (← Internal.check env #[])
  -- A body edit reuses the environment and captures it again with a later sequence.
  Internal.capture env 9
  requireStatus "recapture of a failed environment" .unknown (← Internal.check env #[])
  -- A new header environment is captured afresh.
  let reloaded ← mkEmptyEnvironment
  Internal.capture reloaded 11
  requireStatus "capture of a new environment" .current (← Internal.check reloaded #[])
  requireStatus "check of the replaced environment" .unknown (← Internal.check env #[])

/-- A module whose trace is missing at capture stays unresolved for that environment, even once the
trace is back; loading the module again resolves it. POSIX only because the
loaded `.olean` stays mapped, and Windows may not let the case remove a mapped file. -/
@[beam_case inprocess "lsp.import-basis.missing-trace-stays-unresolved" on posix]
def checkMissingTraceStaysUnresolved : IO Unit := BeamTest.Fixture.withScratchDir fun root => do
  let searchPath ← searchPathRef.get
  try
    searchPathRef.set (root :: searchPath)
    -- The module imports nothing, not even `Init`, so it is the only one the capture looks up.
    writeModule ((← mkEmptyEnvironment).setMainModule `TracedDep) (root / "TracedDep.olean")
    let load := importModules #[{ module := `TracedDep }] {}
    let env ← load
    Internal.capture env 5
    IO.FS.writeFile (root / "TracedDep.trace") "{}"
    Internal.capture env 9
    let result ← Internal.check env #[]
    requireStatus "recapture once the trace is back" .unknown result
    unless result.unresolvedImports == #["TracedDep"] do
      throw <| IO.userError s!"expected TracedDep unresolved, got {(toJson result).compress}"
    let reloaded ← load
    Internal.capture reloaded 11
    requireStatus "capture of the reloaded module" .current (← Internal.check reloaded #[])
  finally
    searchPathRef.set searchPath

end BeamTest.LSP.ImportBasisStateTest
