/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

/-! In-process standard streams: run an action over buffers instead of the process's own. -/

namespace BeamTest.Stdio

structure Exit where
  code : UInt32
  stdout : String
  stderr : String

/-- Run `action` with `stdin` as standard input, capturing standard output and error. -/
def capture (action : IO UInt32) (stdin : String := "") : IO Exit := do
  let input ← IO.mkRef ({ data := stdin.toUTF8 } : IO.FS.Stream.Buffer)
  let out ← IO.mkRef ({} : IO.FS.Stream.Buffer)
  let err ← IO.mkRef ({} : IO.FS.Stream.Buffer)
  let code ← IO.withStdin (.ofBuffer input) <| IO.withStdout (.ofBuffer out) <|
    IO.withStderr (.ofBuffer err) action
  let text (name : String) (ref : IO.Ref IO.FS.Stream.Buffer) : IO String := do
    let some text := String.fromUTF8? (← ref.get).data
      | throw <| IO.userError s!"the action wrote invalid UTF-8 to {name}"
    pure text
  pure { code, stdout := ← text "stdout" out, stderr := ← text "stderr" err }

end BeamTest.Stdio
