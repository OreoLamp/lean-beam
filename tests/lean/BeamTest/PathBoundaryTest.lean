/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Path
import BeamTest.Case
import BeamTest.Assert

namespace BeamTest.PathBoundaryTest

private def separator := String.singleton System.FilePath.pathSeparator

private def filesystemRoot : System.FilePath :=
  if System.Platform.isWindows then "C:\\" else "/"

-- FilePath.join inserts a separator even at a filesystem root. Keep these fixtures canonical.
private def rooted (name : String) : System.FilePath :=
  System.FilePath.mk (filesystemRoot.toString ++ name)

private def projectRoot := rooted "beam-root"
private def childPath := projectRoot / "src" / "Main.lean"
private def siblingPath := rooted "beam-root-other" / "Main.lean"
private def outsidePath := rooted "other-root" / "Main.lean"

private def trailingRoot := System.FilePath.mk (projectRoot.toString ++ separator)

private def unicodeRoot := rooted "données λ"

/-- Path containment, relative spelling and module names, on the host's separators. Each row's
label is its expression. -/
@[beam_case pure "path.boundary"]
def boundary : Except String Unit := do
  let rows : List (String × Bool) := [
    -- Exact roots, descendants, and paths outside the directory boundary.
    ("Beam.pathRelativeToRoot? projectRoot projectRoot == some \".\"", Beam.pathRelativeToRoot? projectRoot projectRoot == some "."),
    ("Beam.pathRelativeToRootOrSelf projectRoot projectRoot == \".\"", Beam.pathRelativeToRootOrSelf projectRoot projectRoot == "."),
    ("Beam.pathRelativeToRoot? projectRoot childPath == some (\"src\" ++ separator ++ \"Main.lean\")", Beam.pathRelativeToRoot? projectRoot childPath == some ("src" ++ separator ++ "Main.lean")),
    ("Beam.pathRelativeToRootOrSelf projectRoot childPath == \"src\" ++ separator ++ \"Main.lean\"", Beam.pathRelativeToRootOrSelf projectRoot childPath == "src" ++ separator ++ "Main.lean"),
    ("Beam.pathRelativeToRoot? projectRoot siblingPath == none", Beam.pathRelativeToRoot? projectRoot siblingPath == none),
    ("Beam.pathRelativeToRootOrSelf projectRoot siblingPath == siblingPath.toString", Beam.pathRelativeToRootOrSelf projectRoot siblingPath == siblingPath.toString),
    ("Beam.pathRelativeToRoot? projectRoot outsidePath == none", Beam.pathRelativeToRoot? projectRoot outsidePath == none),
    ("Beam.pathRelativeToRootOrSelf projectRoot outsidePath == outsidePath.toString", Beam.pathRelativeToRootOrSelf projectRoot outsidePath == outsidePath.toString),
    -- A filesystem root already has its boundary separator; it must not become `//` or `C:\\`.
    ("Beam.pathRelativeToRoot? filesystemRoot filesystemRoot == some \".\"", Beam.pathRelativeToRoot? filesystemRoot filesystemRoot == some "."),
    ("Beam.pathRelativeToRoot? filesystemRoot (rooted \"Main.lean\") == some \"Main.lean\"", Beam.pathRelativeToRoot? filesystemRoot (rooted "Main.lean") == some "Main.lean"),
    ("Beam.leanModuleNameForPath? filesystemRoot (rooted \"Foo\" / \"Bar.lean\") == some \"Foo.Bar\"", Beam.leanModuleNameForPath? filesystemRoot (rooted "Foo" / "Bar.lean") == some "Foo.Bar"),
    ("Beam.pathRelativeToRoot? trailingRoot (projectRoot / \"Main.lean\") == some \"Main.lean\"", Beam.pathRelativeToRoot? trailingRoot (projectRoot / "Main.lean") == some "Main.lean"),
    ("Beam.pathRelativeToRoot? trailingRoot siblingPath == none", Beam.pathRelativeToRoot? trailingRoot siblingPath == none),
    -- Relative and rooted module names share the same native separator handling.
    ("Beam.leanModuleNameFromRelPath? \"Main.lean\" == some \"Main\"", Beam.leanModuleNameFromRelPath? "Main.lean" == some "Main"),
    ("Beam.leanModuleNameFromRelPath? (\"Foo\" ++ separator ++ \"Bar\" ++ separator ++ \"Baz.lean\") == some \"Foo.Bar.Baz\"", Beam.leanModuleNameFromRelPath? ("Foo" ++ separator ++ "Bar" ++ separator ++ "Baz.lean") == some "Foo.Bar.Baz"),
    ("Beam.leanModuleNameFromRelPath? (\"Foo\" ++ separator ++ \"Bar.txt\") == none", Beam.leanModuleNameFromRelPath? ("Foo" ++ separator ++ "Bar.txt") == none),
    ("Beam.leanModuleNameForPath? projectRoot (projectRoot / \"Foo\" / \"Bar.lean\") == some \"Foo.Bar\"", Beam.leanModuleNameForPath? projectRoot (projectRoot / "Foo" / "Bar.lean") == some "Foo.Bar"),
    ("Beam.leanModuleNameForPath? projectRoot (projectRoot / \"Foo\" / \"Bar.txt\") == none", Beam.leanModuleNameForPath? projectRoot (projectRoot / "Foo" / "Bar.txt") == none),
    ("Beam.leanModuleNameForPath? projectRoot outsidePath == none", Beam.leanModuleNameForPath? projectRoot outsidePath == none),
    -- Dropping the root prefix must count Unicode characters consistently with path splitting.
    ("Beam.pathRelativeToRoot? unicodeRoot (unicodeRoot / \"Málaga.lean\") == some \"Málaga.lean\"", Beam.pathRelativeToRoot? unicodeRoot (unicodeRoot / "Málaga.lean") == some "Málaga.lean"),
    ("Beam.leanModuleNameForPath? unicodeRoot (unicodeRoot / \"Málaga.lean\") == some \"Málaga\"", Beam.leanModuleNameForPath? unicodeRoot (unicodeRoot / "Málaga.lean") == some "Málaga"),
    -- Admission compares canonical identities without changing the retained path spelling.
    ("Beam.isCanonicalPathWithinRoot projectRoot projectRoot", Beam.isCanonicalPathWithinRoot projectRoot projectRoot),
    ("Beam.isCanonicalPathWithinRoot projectRoot childPath", Beam.isCanonicalPathWithinRoot projectRoot childPath),
    ("!Beam.isCanonicalPathWithinRoot projectRoot siblingPath", !Beam.isCanonicalPathWithinRoot projectRoot siblingPath),
    ("!Beam.isCanonicalPathWithinRoot projectRoot outsidePath", !Beam.isCanonicalPathWithinRoot projectRoot outsidePath),
    ("Beam.isCanonicalPathWithinRoot filesystemRoot childPath", Beam.isCanonicalPathWithinRoot filesystemRoot childPath),
    ("Beam.isCanonicalPathWithinRoot trailingRoot childPath", Beam.isCanonicalPathWithinRoot trailingRoot childPath),
    ("Beam.isCanonicalPathWithinRoot unicodeRoot (unicodeRoot / \"Málaga.lean\")", Beam.isCanonicalPathWithinRoot unicodeRoot (unicodeRoot / "Málaga.lean")),
    ("Beam.isCanonicalPathWithinRoot (rooted \"Beam-Root\") childPath == System.Platform.isWindows", Beam.isCanonicalPathWithinRoot (rooted "Beam-Root") childPath == System.Platform.isWindows),
    ("!Beam.isCanonicalPathWithinRoot (rooted \"Beam-Root\") siblingPath", !Beam.isCanonicalPathWithinRoot (rooted "Beam-Root") siblingPath),
    ("!Beam.isCanonicalPathWithinRoot \"C:\\beam-root\" \"D:\\beam-root\\Main.lean\"", !Beam.isCanonicalPathWithinRoot "C:\\beam-root" "D:\\beam-root\\Main.lean")
  ]
  for (label, holds) in rows do
    BeamTest.Assert.Pure.require label holds

end BeamTest.PathBoundaryTest
