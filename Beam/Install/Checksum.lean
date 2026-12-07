/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Installation.Components

open Lean

/- Construction-only byte hashing. Runtime selection never depends on checksum subprocesses. -/
namespace Beam.Install.Checksum

/-- Read the digest from one checksum tool run. Both tools prefix the line with one backslash
when they escape the filename. -/
def parseDigest (exitCode : UInt32) (stdout stderr : String) : Except String String := do
  unless exitCode == 0 do throw s!"SHA-256 command failed ({exitCode}): {stderr}"
  let token := (stdout.splitOn " ").headD ""
  let hash := if token.startsWith "\\" then (token.drop 1).toString else token
  unless Beam.Installation.hexDigest 64 hash do throw s!"invalid SHA-256 digest: {repr token}"
  pure hash

private def digestOutput (output : IO.Process.Output) : IO String :=
  IO.ofExcept <| (parseDigest output.exitCode output.stdout output.stderr).mapError IO.userError

/-- One checksum tool choice for a construction operation and its verified staging results. -/
structure Context where
  private mk ::
  private command : String
  private arguments : Array String

/-- Supported checksum commands, in preference order. -/
def tools : Array (String × Array String) := #[
  ("sha256sum", #["--binary"]), ("shasum", #["-a", "256", "--binary"])
]

/-- The tool as a context when its `--version` probe succeeds. -/
def probe (tool : String × Array String) : IO (Option Context) := do
  let (cmd, args) := tool
  let usable ← try
    let output ← IO.Process.output { cmd, args := #["--version"] }
    pure (output.exitCode == 0)
  catch _ => pure false
  pure <| if usable then some ⟨cmd, args⟩ else none

def select : IO Context := do
  for tool in tools do
    if let some context ← probe tool then return context
  throw <| IO.userError "installation construction requires sha256sum or shasum"

def Context.fileHash (context : Context) (path : System.FilePath) : IO String := do
  digestOutput (← IO.Process.output {
    cmd := context.command, args := context.arguments.push path.toString
  })

def Context.textHash (context : Context) (text : String) : IO String := do
  digestOutput (← IO.Process.output { cmd := context.command, args := context.arguments } (some text))

end Beam.Install.Checksum
