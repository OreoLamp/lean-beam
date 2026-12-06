/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Lean

namespace BeamTest.Broker.TestUtil

def repoRoot : IO System.FilePath := do
  IO.FS.realPath <| System.FilePath.mk "."

/-- Return the check's outcome with cleanup issues added, so neither hides the other. -/
def finishWithIssues (outcome : Except IO.Error α) (issues : Array String) : IO α := do
  if issues.isEmpty then
    IO.ofExcept outcome
  else
    let failures := match outcome with
      | .ok _ => issues
      | .error err => #[err.toString] ++ issues
    throw <| IO.userError (String.intercalate "\n" failures.toList)

/-- Report a failed cleanup alongside the primary fixture error. -/
def withFixtureCleanup (check : IO α) (cleanup : IO Unit) : IO α := do
  let outcome ← check.toBaseIO
  let issues ← match ← cleanup.toBaseIO with
    | .ok () => pure #[]
    | .error err => pure #[err.toString]
  finishWithIssues outcome issues

/-- Run `check` in an exclusive, canonical directory created under `TMPDIR`, then remove it.
Under the test runner `TMPDIR` lies inside the runner's owned scratch, which also covers a killed
test. A cleanup failure is reported with the check's failure, never instead of it. `check` must
settle every process it started before it returns. -/
def withScratchDir (check : System.FilePath → IO α) : IO α := do
  let allocated ← IO.FS.createTempDir
  let outcome ← (do check (← IO.FS.realPath allocated)).toBaseIO
  let issues ← match ← (IO.FS.removeDirAll allocated).toBaseIO with
    | .ok () => pure #[]
    | .error err => pure #[s!"scratch cleanup failed at {allocated}: {err}"]
  finishWithIssues outcome issues

/-- Run `check` with `<scratch>/<stem>`, which does not exist yet: `check` creates it, for example
by copying a fixture, or keeps it deliberately absent. The stem names the case in failures. -/
def withScratchProject (stem : String) (check : System.FilePath → IO α) : IO α :=
  withScratchDir fun scratch => check (scratch / stem)

def copySaveProjectFixture (dest : System.FilePath) : IO Unit := do
  let src := (← repoRoot) / "tests" / "save_olean_project"
  IO.FS.createDirAll dest
  let out ← IO.Process.output {
    cmd := "rsync"
    -- Local wrapper/install tests may leave an ignored runtime cache in this source fixture. It is
    -- neither fixture input nor safe to duplicate into every isolated broker test project.
    args := #["-a", "--exclude", ".beam/", "--exclude", ".lake/", s!"{src.toString}/", s!"{dest.toString}/"]
  }
  if out.exitCode != 0 then
    throw <| IO.userError s!"failed to copy save_olean_project fixture\n{out.stderr}"

def saveWarningFileText (marker : String) : String :=
  String.intercalate "\n" [
    "def bVal : Nat := 1",
    "",
    "set_option linter.unusedVariables true in",
    "theorem warnOnly (n : Nat) : True := by",
    "  trivial",
    "",
    marker
  ] ++ "\n"

def writeSaveWarningFile (root : System.FilePath) (marker : String) : IO Unit := do
  IO.FS.writeFile (root / "SaveSmoke" / "B.lean") (saveWarningFileText marker)

end BeamTest.Broker.TestUtil
