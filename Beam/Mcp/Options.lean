/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Mcp.Admission

namespace Beam.Mcp

/-- Memory-bounding policy for MCP workspace runtimes and per-workspace open Lean documents.
Eviction is never observable as a different answer: an evicted workspace or document is recreated
on its next use, at the cost of a fresh Lake load and re-elaboration. -/
structure EvictionPolicy where
  /-- Idle seconds before evicting a workspace runtime (`0` disables idle TTL eviction). -/
  workspaceIdleTimeoutSec : Nat := 300
  /-- Maximum active workspaces before LRU-evicting idle ones (`0` disables the cap). -/
  maxWorkspaces : Nat := 3
  /-- Maximum simultaneously open Lean docs per workspace before LRU-closing idle ones (`0` disables). -/
  maxOpenDocs : Nat := 8
  deriving BEq, Repr

structure Options where
  showVersion : Bool := false
  /-- Ordinary execution-admission pool; workspace drops and observation keep fixed reserves. -/
  maxUnfinishedRequests : Nat := Admission.defaultOrdinaryLimit
  eviction : EvictionPolicy := {}

private def parseNonNegNat (flag value : String) : Except String Nat :=
  match value.toNat? with
  | some n => pure n
  | none => throw s!"{flag} expects a non-negative integer, got '{value}'"

def usage : String :=
  String.intercalate "\n" [
    "usage: lean-beam-mcp",
    "       lean-beam-mcp --version",
    s!"       lean-beam-mcp --max-unfinished-requests N   (1..{Admission.maxOrdinaryLimit}, default {Admission.defaultOrdinaryLimit})",
    s!"       lean-beam-mcp --workspace-idle-timeout SEC  (0 disables, default {({} : EvictionPolicy).workspaceIdleTimeoutSec})",
    s!"       lean-beam-mcp --max-workspaces N            (0 disables, default {({} : EvictionPolicy).maxWorkspaces})",
    s!"       lean-beam-mcp --max-open-docs N             (0 disables, default {({} : EvictionPolicy).maxOpenDocs})",
    "",
    "Runs the experimental Lean Beam MCP server over newline-delimited JSON-RPC on stdio.",
    "Every workspace-bound tool call carries {\"workspace\":{\"root\":\"/absolute/project\"}}.",
    "--version prints the MCP server version, protocol revision, and available resolved identity paths.",
    "--max-unfinished-requests bounds queued, running, and cancelled-but-unsettled ordinary requests.",
    "--workspace-idle-timeout, --max-workspaces, and --max-open-docs bound idle Lean worker memory.",
    "Runtime components come exclusively from this installation's recorded target set.",
    "Only curated Lean tools are exposed; raw LSP and broker escape hatches are intentionally absent."
  ]

partial def parseOptions (opts : Options) : List String → Except String Options
  | [] => pure opts
  | "--version" :: rest =>
      parseOptions { opts with showVersion := true } rest
  | "--max-unfinished-requests" :: value :: rest => do
      match Admission.parseOrdinaryLimit value with
      | .ok limit => parseOptions { opts with maxUnfinishedRequests := limit } rest
      | .error err => throw s!"{err}\n\n{usage}"
  | ["--max-unfinished-requests"] =>
      throw s!"--max-unfinished-requests requires a value\n\n{usage}"
  | "--workspace-idle-timeout" :: value :: rest => do
      match parseNonNegNat "--workspace-idle-timeout" value with
      | .ok secs => parseOptions { opts with eviction.workspaceIdleTimeoutSec := secs } rest
      | .error err => throw s!"{err}\n\n{usage}"
  | ["--workspace-idle-timeout"] =>
      throw s!"--workspace-idle-timeout requires a value\n\n{usage}"
  | "--max-workspaces" :: value :: rest => do
      match parseNonNegNat "--max-workspaces" value with
      | .ok n => parseOptions { opts with eviction.maxWorkspaces := n } rest
      | .error err => throw s!"{err}\n\n{usage}"
  | ["--max-workspaces"] =>
      throw s!"--max-workspaces requires a value\n\n{usage}"
  | "--max-open-docs" :: value :: rest => do
      match parseNonNegNat "--max-open-docs" value with
      | .ok n => parseOptions { opts with eviction.maxOpenDocs := n } rest
      | .error err => throw s!"{err}\n\n{usage}"
  | ["--max-open-docs"] =>
      throw s!"--max-open-docs requires a value\n\n{usage}"
  | "-h" :: _ | "--help" :: _ =>
      throw usage
  | arg :: _ =>
      throw s!"unexpected lean-beam-mcp argument '{arg}'\n\n{usage}"

end Beam.Mcp
