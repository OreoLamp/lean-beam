/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Fixture

/-!
A held operation with a start receipt and an explicit release (N3). Here it holds a document's
elaboration: the document's `hold` tactic writes `started` in the gate's directory, then waits for
`release` while honouring the worker's cancellation, so a case observes a request that is
genuinely pending instead of racing a sleep.
-/

namespace BeamTest.LSP

structure Gate where
  dir : System.FilePath
  deriving Inhabited

namespace Gate

/-- A gate in its own scratch directory, which the scratch root's owner removes. It outlives the
scenario: its case releases it after the server is reaped, so a held worker a killed server left
behind still finishes, and that release needs the directory. -/
def create : IO Gate := do
  pure { dir := ← BeamTest.Fixture.createScratchDir }

/-- The 0-based line and character of the held proof's `trivial`, after `hold`. -/
def heldLine : Nat := 15
def heldCharacter : Nat := 2
/-- A body line before the held proof: an edit there stales the proof without touching the header. -/
def bodyLine : Nat := 12

/-- Write the held document into the gate's directory and return its path. Its proof elaborates
only once the gate is released or the worker cancels the elaboration. -/
def document (gate : Gate) (name := "Held") : IO System.FilePath := do
  let path := gate.dir / s!"{name}.lean"
  IO.FS.writeFile path <| String.intercalate "\n" [
    "import Lean.Elab.Command",
    "open Lean Elab Tactic",
    "",
    "elab \"hold\" : tactic => do",
    s!"  let dir : System.FilePath := {gate.dir.toString.quote}",
    "  IO.FS.withFile (dir / \"started\") .append (·.putStrLn \"\")",
    "  repeat",
    "    if ← (dir / \"release\").pathExists then break",
    "    if let some tk := (← readThe Core.Context).cancelTk? then",
    "      if ← tk.isSet then throwInterruptException",
    "    IO.sleep 5",
    "",
    "-- The case's runAt targets `trivial`, so it waits on the held `hold`.",
    "example : True := by",
    "  hold",
    "  trivial",
    ""]
  pure path

/-- The 0-based lines where `pollDocument`'s command and tactic loops can run (`runAt` at character 2). -/
def pollCommandLine : Nat := 25
def pollTacticLine : Nat := 28

/-- Write a document whose `poll_cmd` command and `poll_tac` tactic each record a start in `started`,
then spin until the worker cancels them: one polls `Core.checkInterrupted`, the other the cancel
token. Nothing in the document itself runs them; a case runs them with `runAt`. -/
def pollDocument (gate : Gate) (name := "Poll") : IO System.FilePath := do
  let path := gate.dir / s!"{name}.lean"
  IO.FS.writeFile path <| String.intercalate "\n" [
    "import Lean.Elab.Command",
    "open Lean Elab Command Tactic",
    "",
    "private def receipt : IO Unit :=",
    s!"  IO.FS.withFile (System.FilePath.mk {(gate.dir / "started").toString.quote}) .append (·.putStrLn \"\")",
    "",
    "private partial def spinCommand : CoreM Unit := do",
    "  IO.sleep 5",
    "  Core.checkInterrupted",
    "  spinCommand",
    "",
    "private partial def spinTactic : TacticM Unit := do",
    "  IO.sleep 5",
    "  if let some tk := (← readThe Core.Context).cancelTk? then",
    "    if ← tk.isSet then throwInterruptException",
    "  spinTactic",
    "",
    "elab \"poll_cmd\" : command => do",
    "  receipt",
    "  liftCoreM spinCommand",
    "",
    "elab \"poll_tac\" : tactic => do",
    "  receipt",
    "  spinTactic",
    "",
    "def anchor : Nat := 0",
    "",
    "example : True := by",
    "  trivial",
    ""]
  pure path

/-- How many held elaborations or poll loops have started, counting re-elaborations after edits. -/
def started (gate : Gate) : IO Nat := do
  let path := gate.dir / "started"
  if ← path.pathExists then pure (← IO.FS.readFile path).length else pure 0

/-- Wait until `count` held elaborations have started. -/
def awaitStarted (gate : Gate) (count := 1) (timeoutMs : Nat := 60000) : IO Unit := do
  let deadline := (← IO.monoMsNow) + timeoutMs
  repeat
    if (← gate.started) ≥ count then return
    if (← IO.monoMsNow) ≥ deadline then
      throw <| IO.userError
        s!"{count} held elaborations in {gate.dir} did not start within {timeoutMs} ms ({← gate.started} did)"
    IO.sleep 5

/-- Let every elaboration held by this gate finish. Idempotent. -/
def release (gate : Gate) : IO Unit :=
  IO.FS.writeFile (gate.dir / "release") ""

end Gate

end BeamTest.LSP
