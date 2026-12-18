/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

/-!
Absolute fixture paths for cases that never touch the filesystem. A workspace root must be absolute
on the host (`/repo` is not, on Windows), so such cases spell their root under `filesystemRoot` and
take each URI from `System.Uri.pathToUri`, as Lean spells it.
-/

namespace BeamTest.NativePath

/-- The host's filesystem root: `C:\` on Windows, `/` elsewhere. -/
def filesystemRoot : System.FilePath :=
  if System.Platform.isWindows then "C:\\" else "/"

/-- `name` directly under `filesystemRoot`. `FilePath.join` would insert a second separator there. -/
def rooted (name : String) : System.FilePath :=
  System.FilePath.mk (filesystemRoot.toString ++ name)

end BeamTest.NativePath
