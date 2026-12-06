/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.WorkspaceOutput

namespace BeamTest.Broker.ProcessFixture

open Beam.WorkspaceOutput

private def produceOutput (flood : Bool) : IO Unit := do
  let stdout ← IO.getStdout
  let stderr ← IO.getStderr
  stdout.putStr "α"
  stdout.flush
  stderr.putStr "warning"
  stderr.flush
  unless (← (← IO.getStdin).getLine) == "release\n" do
    throw <| IO.userError "output producer was not released"
  let fragment := String.ofList (List.replicate chunkLimit 'x')
  while flood do
    stdout.putStr fragment
    stdout.flush
  -- The parent stops consuming while this exceeds both pipe capacity and its pending budget.
  stdout.putStr (String.ofList (List.replicate (2 * byteLimit) 'x'))
  -- Exercise malformed and incomplete UTF-8 independently of typed result transport.
  stdout.write (ByteArray.mk #[255, 226])
  stdout.flush

def main (args : List String) : IO Unit :=
  match args with
  | ["--workspace-output-producer"] => produceOutput false
  | ["--workspace-output-flood"] => produceOutput true
  | _ => throw <| IO.userError "unexpected process fixture arguments"

end BeamTest.Broker.ProcessFixture

def main := BeamTest.Broker.ProcessFixture.main
