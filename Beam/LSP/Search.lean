/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Lean
import Lean.Server.FileWorker.RequestHandling
import Lean.Server.Requests
import Beam.LSP.Lib.Request

open Lean
open Lean.Server
open Lean.Server.RequestM
open Beam.LSP.Lib

/-
Environment-wide declaration search over imported libraries and local definitions.

This family owns `$/lean/search`, filtering out internal compiler helpers, ranking matches, and
formatting types and first-line docstrings only for the top bounded hits.
-/
namespace Beam.LSP.Search

/-- JSON-RPC method name for searching declarations in the elaborated document environment. -/
def method : String := "$/lean/search"

def defaultLimit : Nat := 20
def maxLimit : Nat := 50

/-- Coarse declaration kind filter/tag for `$/lean/search`. -/
inductive DeclKind where
  | «theorem»
  | «def»
  | «inductive»
  | «structure»
  | «class»
  | «abbrev»
  | «opaque»
  | «axiom»
  | other
  deriving BEq, Repr

def DeclKind.key : DeclKind → String
  | .theorem => "theorem"
  | .def => "def"
  | .inductive => "inductive"
  | .structure => "structure"
  | .class => "class"
  | .abbrev => "abbrev"
  | .opaque => "opaque"
  | .axiom => "axiom"
  | .other => "other"

instance : ToJson DeclKind where
  toJson kind := toJson kind.key

instance : FromJson DeclKind where
  fromJson?
    | .str "theorem" => .ok .theorem
    | .str "def" => .ok .def
    | .str "inductive" => .ok .inductive
    | .str "structure" => .ok .structure
    | .str "class" => .ok .class
    | .str "abbrev" => .ok .abbrev
    | .str "opaque" => .ok .opaque
    | .str "axiom" => .ok .axiom
    | .str "other" => .ok .other
    | j => .error s!"expected declaration kind, got {j.compress}"

/-- Request payload for declaration search across a document's imports and definitions. -/
structure Params where
  textDocument : Lean.Lsp.VersionedTextDocumentIdentifier
  query : String := ""
  modulePrefix? : Option String := none
  kind? : Option DeclKind := none
  limit? : Option Nat := none
  deriving FromJson, ToJson

instance : Lean.Lsp.FileSource Params where
  fileSource p := p.textDocument.uri

/-- One declaration hit returned by `$/lean/search`. -/
structure SearchHit where
  name : String
  kind : DeclKind
  type : String
  module? : Option String := none
  doc? : Option String := none
  deriving FromJson, ToJson

/-- Typed success payload for `$/lean/search`. -/
structure Result where
  hits : Array SearchHit := #[]
  totalMatches : Nat := 0
  truncated : Bool := false
  deriving FromJson, ToJson

private def classifyConstant (env : Environment) (name : Name) : ConstantInfo → DeclKind
  | .thmInfo _ => .theorem
  | .defnInfo _ =>
      if Lean.getReducibilityStatusCore env name == .reducible then .abbrev else .def
  | .inductInfo _ =>
      if Lean.isClass env name then .class
      else if Lean.isStructure env name then .structure
      else .inductive
  | .opaqueInfo _ => .opaque
  | .axiomInfo _ => .axiom
  | .ctorInfo _ | .recInfo _ | .quotInfo _ => .other

private def visibleDisplayName? (env : Environment) (name : Name) : Option Name :=
  let displayName? :=
    if Lean.isPrivateName name then
      if (env.getModuleIdxFor? name).isSome then
        none
      else
        some (Lean.privateToUserName name)
    else
      some name
  match displayName? with
  | none => none
  | some displayName =>
      if displayName.isInternal ||
          displayName.isInternalDetail ||
          Lean.isAuxRecursor env name ||
          Lean.isNoConfusion env name ||
          Lean.Meta.isMatcherCore env name then
        none
      else
        some displayName

private def moduleNameFor? (env : Environment) (name : Name) : Option String :=
  match env.getModuleIdxFor? name with
  | some idx => env.header.moduleNames[idx.toNat]?.map (·.toString)
  | none =>
      if env.mainModule.isAnonymous then none else some env.mainModule.toString

private def matchesModulePrefix (modulePrefix? : Option String) (module? : Option String) : Bool :=
  match modulePrefix? with
  | none => true
  | some pref =>
      match module? with
      | none => false
      | some modName => modName == pref || modName.startsWith (pref ++ ".")

private def tokenizeQuery (query : String) : List String :=
  let (tokens, curr) := query.toLower.toList.foldl (init := ([], [])) fun (tokens, curr) ch =>
    if ch.isWhitespace then
      if curr.isEmpty then (tokens, []) else (String.ofList curr.reverse :: tokens, [])
    else
      (tokens, ch :: curr)
  let tokens := if curr.isEmpty then tokens else String.ofList curr.reverse :: tokens
  tokens.reverse

private structure Candidate where
  priority : Nat
  name : Name
  nameStr : String
  kind : DeclKind
  type : Expr
  module? : Option String

private def matchPriority
    (queryLower : String)
    (tokens : List String)
    (name : Name)
    (nameLower : String) : Nat :=
  let lastLower := match name with
    | .str _ s => s.toLower
    | _ => nameLower
  if !queryLower.isEmpty && nameLower == queryLower then
    0
  else if !queryLower.isEmpty && lastLower == queryLower then
    1
  else if !queryLower.isEmpty && lastLower.startsWith queryLower then
    2
  else if !tokens.isEmpty && tokens.all (lastLower.contains ·) then
    3
  else
    4

private def considerConstant
    (env : Environment)
    (queryLower : String)
    (tokens : List String)
    (modulePrefix? : Option String)
    (kind? : Option DeclKind)
    (matchesAcc : Array Candidate)
    (name : Name)
    (cinfo : ConstantInfo) : Array Candidate :=
  match visibleDisplayName? env name with
  | none => matchesAcc
  | some displayName =>
      let kind := classifyConstant env name cinfo
      if kind?.any (· != kind) then
        matchesAcc
      else
        let module? := moduleNameFor? env name
        if !matchesModulePrefix modulePrefix? module? then
          matchesAcc
        else
          let nameStr := displayName.toString
          let nameLower := nameStr.toLower
          if !tokens.all (nameLower.contains ·) then
            matchesAcc
          else
            matchesAcc.push {
              priority := matchPriority queryLower tokens displayName nameLower
              name
              nameStr
              kind
              type := cinfo.type
              module?
            }

private def firstDocLine? (doc : String) : Option String := do
  let lines := doc.splitOn "\n"
  let some line := lines.find? fun l => !l.trimAscii.toString.isEmpty
    | none
  let trimmed := line.trimAscii.toString
  if trimmed.length > 160 then
    some ((trimmed.take 157).toString ++ "...")
  else
    some trimmed

private def formatHit (env : Environment) (candidate : Candidate) : IO SearchHit := do
  let coreCtx : Core.Context := {
    fileName := "<search>"
    fileMap := default
    options := {}
  }
  let coreState : Core.State := { env }
  let (fmt, _) ← ((Meta.ppExpr candidate.type).run' {} {}).toIO coreCtx coreState
  let doc? := (← Lean.findDocString? env candidate.name).bind firstDocLine?
  return {
    name := candidate.nameStr
    kind := candidate.kind
    type := fmt.pretty (width := 100)
    module? := candidate.module?
    doc?
  }

private def searchInEnv
    (env : Environment)
    (query : String)
    (modulePrefix? : Option String)
    (kind? : Option DeclKind)
    (limit : Nat) : RequestM Result := do
  checkRequestCancelled
  let queryLower := query.toLower
  let tokens := tokenizeQuery query
  let step := fun (count, acc) name cinfo => do
    if count % 4096 == 0 then
      checkRequestCancelled
    pure (count + 1, considerConstant env queryLower tokens modulePrefix? kind? acc name cinfo)
  let (count, candidates) ← env.constants.map₁.foldM (init := (0, #[])) step
  checkRequestCancelled
  let (_, candidates) ← env.constants.map₂.foldlM (init := (count, candidates)) step
  checkRequestCancelled
  let sorted := candidates.qsort fun a b =>
    if a.priority != b.priority then a.priority < b.priority
    else if a.nameStr.length != b.nameStr.length then a.nameStr.length < b.nameStr.length
    else a.nameStr < b.nameStr
  let totalMatches := sorted.size
  let truncated := totalMatches > limit
  let top := sorted.extract 0 (Nat.min limit totalMatches)
  let mut hits := #[]
  for candidate in top do
    checkRequestCancelled
    hits := hits.push (← formatHit env candidate)
  return { hits, totalMatches, truncated }

private def headerEnv (doc : Lean.Server.FileWorker.EditableDocument) :
    ServerTask (Option Environment) :=
  match doc.initSnap.result? with
  | none => .pure none
  | some parsed =>
      parsed.processedSnap.task.asServerTask.mapCheap (·.result?.map (·.cmdState.env))

def handle (p : Params) : RequestM (RequestTask Result) := do
  requireDocumentVersion p.textDocument
  checkRequestCancelled
  let query := p.query.trimAscii.toString
  let modulePrefix? := p.modulePrefix?.map (·.trimAscii.toString) |>.filter (!·.isEmpty)
  if query.isEmpty && modulePrefix?.isNone then
    throw <| RequestError.invalidParams "search requires a non-empty query or modulePrefix"
  let limit ←
    match p.limit? with
    | none => pure defaultLimit
    | some n =>
        if n == 0 || n > maxLimit then
          throw <| RequestError.invalidParams s!"limit must be between 1 and {maxLimit}"
        else
          pure n
  let doc ← RequestM.readDoc
  let barrier := doc.reporter.bindCheap (fun _ => doc.cmdSnaps.waitAll)
  RequestM.bindTaskCostly barrier fun (snaps, _) => do
    checkRequestCancelled
    if let some lastSnap := snaps.getLast? then
      return RequestTask.pure (← searchInEnv lastSnap.env query modulePrefix? p.kind? limit)
    else
      RequestM.mapTaskCostly (headerEnv doc) fun
        | some env => searchInEnv env query modulePrefix? p.kind? limit
        | none => return { hits := #[], totalMatches := 0, truncated := false }

end Beam.LSP.Search
