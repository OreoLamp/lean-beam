/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

namespace BeamTest

/-- A named check. The runner determines its prerequisites and invokes its body. -/
structure Case (Check : Type) where
  id : String
  check : Check

end BeamTest
