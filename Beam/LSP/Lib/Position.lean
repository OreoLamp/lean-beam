/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Lean.Data.Lsp.Basic

/-!
The single owner of Beam's public position convention.

Internally Beam uses LSP positions: 0-based lines and 0-based UTF-16 characters. Every public
surface (CLI arguments and output, MCP inputs and text, and human-readable error messages) uses
1-based lines and 0-based UTF-16 characters, which matches Lean's own `file:line:col` messages.
Convert only through these functions, so a position printed anywhere can be passed back as input.
-/

namespace Beam.LSP.Lib.PublicPosition

/-- Convert a public 1-based line to an LSP line, rejecting `0`. -/
def lineToLsp? (line : Nat) : Option Nat :=
  if line == 0 then none else some (line - 1)

/-- Total conversion for a public line already validated by `lineToLsp?` (`0` maps to `0`). -/
def lineToLsp (line : Nat) : Nat :=
  (lineToLsp? line).getD 0

/-- The public 1-based line of an LSP line. -/
def lineOfLsp (line : Nat) : Nat :=
  line + 1

/-- Render an LSP position as public `line:character` text. -/
def format (pos : Lean.Lsp.Position) : String :=
  s!"{lineOfLsp pos.line}:{pos.character}"

/-- Render an LSP range as public `line:character-line:character` text. -/
def formatRange (range : Lean.Lsp.Range) : String :=
  s!"{format range.start}-{format range.«end»}"

end Beam.LSP.Lib.PublicPosition
