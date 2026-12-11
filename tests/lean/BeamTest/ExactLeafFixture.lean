/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Fixture

/-! A scratch tree of every leaf kind that exact-leaf admission must tell apart, for the primitive's
own case and each caller's. Windows directory links are junctions, as Beam observes them there. -/

namespace BeamTest.ExactLeafFixture

/-- Require `action` to fail with an I/O error that `kind` accepts. -/
def rejectedAs (kind : IO.Error → Bool) (action : IO α) (message : String) : IO Unit := do
  match ← action.toBaseIO with
  | .ok _ => throw <| IO.userError s!"{message}: operation unexpectedly succeeded"
  | .error error =>
      unless kind error do throw <| IO.userError s!"{message}: expected a named I/O error, got {error}"

def missingEntry (error : IO.Error) : Bool := error matches .noFileOrDirectory ..
def wrongEntryType (error : IO.Error) : Bool := error matches .inappropriateType ..
def userError (error : IO.Error) : Bool := error matches .userError _

def makeLink (target link : System.FilePath) (directory := false) : IO Unit := do
  if directory && System.Platform.isWindows then
    BeamTest.Fixture.junction target link
  else
    BeamTest.Fixture.symlink target link (if directory then .dir else .file)

/-- Linked leaves, each of which admission must refuse: file links and directory links, live and
dangling. -/
def linkedLeaves : List String := ["file-link", "dangling-file", "link", "dangling"]

/-- `target/` (with a sentinel), `file`, the `linkedLeaves`, and on POSIX a `fifo`. -/
def create (root : System.FilePath) : IO Unit := do
  IO.FS.createDir (root / "target")
  IO.FS.writeFile (root / "target/sentinel") "existing leaf must stay unchanged"
  IO.FS.createDir (root / "missing-target")
  makeLink (root / "target") (root / "link") true
  makeLink (root / "missing-target") (root / "dangling") true
  IO.FS.removeDir (root / "missing-target")
  IO.FS.writeFile (root / "file") "ordinary file"
  makeLink (root / "file") (root / "file-link")
  makeLink (root / "missing-file") (root / "dangling-file")
  unless System.Platform.isWindows do
    BeamTest.Fixture.fifo (root / "fifo")
    BeamTest.Fixture.setModeBits (root / "fifo") 0o600

end BeamTest.ExactLeafFixture
