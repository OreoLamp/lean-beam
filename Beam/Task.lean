/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

namespace Beam

/-- Run `act` on its own thread. Beam's tasks block on processes, sockets and locks, so they never
take a slot in Lean's bounded worker pool; this is the only place Beam starts an `IO` task.

Settle the task before `main` returns if anything it waits on needs the pool (`Task.map`,
`IO.mapTask`). The runtime waits for dedicated threads at exit but starts no pool worker by then, so
such a task would keep the process alive forever. -/
def dedicatedTask (act : IO α) : BaseIO (Task (Except IO.Error α)) :=
  IO.asTask act (prio := .dedicated)

end Beam
