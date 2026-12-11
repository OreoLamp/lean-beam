/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

namespace Beam

/-- Run `act` on its own thread. Beam's tasks block on processes, sockets and locks, so they never
take a slot in Lean's bounded worker pool; this is the only place Beam starts an `IO` task. -/
def dedicatedTask (act : IO α) : BaseIO (Task (Except IO.Error α)) :=
  IO.asTask act (prio := .dedicated)

end Beam
