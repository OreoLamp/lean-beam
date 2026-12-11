/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Broker.Server
import Beam.Daemon.Debug
import Beam.Lean.Workspace
import Beam.Mcp.Options
import Beam.Mcp.Protocol
import Beam.Mcp.Reporting
import Beam.Mcp.SetupError
import Beam.System
import Beam.Workspace
import Beam.Version
import Std.Internal.UV.Timer

open Lean

/-!
Typed MCP request handling independent of the stdio transport.

`Beam.Mcp.StdioServer` owns concurrent request coordination, cancellation, lifecycle barriers, and
transport I/O. The declarations under `Internal` are the narrow bridge used by that coordinator.
The protocol transitions there decide lifecycle changes from validated input. The handlers apply
those decisions under the protocol mutex.
-/

namespace Beam.Mcp.Server

open Beam.Output

structure Internal.OwnedWorkspace where
  root : System.FilePath
  description : Beam.Runtime.Description
  serial : Nat
  lastActivityNanos : Nat := 0
  inFlight : Nat := 0
  evicting? : Option (IO.Promise Unit) := none

structure Internal.EvictionClaim where
  workspaceId : Beam.Broker.WorkspaceId
  root : System.FilePath
  serial : Nat
  broker : Beam.Broker.ServerRuntime
  done : IO.Promise Unit

structure Internal.OwnedRuntime where
  broker : Beam.Broker.ServerRuntime
  /-- MCP admission evidence and instance tokens; the broker owns workspace membership. -/
  workspaces : Std.HashMap Beam.Broker.WorkspaceId Internal.OwnedWorkspace := {}

inductive Internal.RuntimeState where
  | active (owned? : Option Internal.OwnedRuntime)
  | closed (cleanup : IO.Promise (Except IO.Error Unit))

def Internal.RuntimeState.owned? : Internal.RuntimeState → Option Internal.OwnedRuntime
  | .active owned? => owned?
  | .closed _ => none

private def runtimeClosedError : RpcError :=
  RpcError.invalidRequest "MCP session is closed"

structure ServerState where
  protocol : Std.Mutex ProtocolState
  private runtime : Std.Mutex Internal.RuntimeState
  /-- Allocated under `runtime`; never reset when a workspace/runtime is dropped. -/
  private nextWorkspaceInstance : IO.Ref Nat

def ServerState.create : IO ServerState := do
  pure {
    protocol := ← Std.Mutex.new .undecided
    runtime := ← Std.Mutex.new (.active none)
    nextWorkspaceInstance := ← IO.mkRef 0
  }

def ServerState.protocolState (state : ServerState) : IO ProtocolState :=
  state.protocol.atomically get

/-- The runtime cell's current value, for lifetime fault cases. -/
def Internal.ServerState.runtimeSnapshot (state : ServerState) : IO Internal.RuntimeState :=
  state.runtime.atomically get

/-- Install a runtime fixture and, optionally, the next workspace instance allocated under it, for
lifetime fault cases. -/
def Internal.ServerState.install (state : ServerState) (runtime : Internal.RuntimeState)
    (nextWorkspaceInstance? : Option Nat := none) : IO Unit :=
  state.runtime.atomically do
    set runtime
    if let some next := nextWorkspaceInstance? then state.nextWorkspaceInstance.set next

def Internal.serverRuntime? (state : ServerState) : IO (Option Beam.Broker.ServerRuntime) :=
  state.runtime.atomically do return (← get).owned?.map (·.broker)

/-- Permanently close admission, detach the runtime, and share its exact cleanup outcome. -/
def ServerState.closeRuntime (state : ServerState) : IO Unit := do
  let cleanup ← IO.Promise.new
  let (owned?, completion, first) ← state.runtime.atomically do
    match ← get with
    | .closed completion => pure (none, completion, false)
    | .active owned? =>
        set (Internal.RuntimeState.closed cleanup)
        pure (owned?, cleanup, true)
  if first then
    let result ← try
      if let some owned := owned? then owned.broker.close
      pure (.ok ())
    catch error => pure (.error error)
    completion.resolve result
  let some result ← IO.wait completion.result?
    | throw <| IO.userError "MCP runtime cleanup promise was dropped"
  match result with
  | .ok () => pure ()
  | .error error => throw error

/-- Delivery policy is selected by the producer, never inferred from a JSON envelope. -/
inductive NotificationDelivery where
  | diagnostic
  | replaceableProgress

structure NotificationSink where
  send : NotificationDelivery → Json → IO Unit := fun _ _ => pure ()
  attachWorkspaceOutput? :
    Option (WorkspaceTextContext → IO (Except RpcError Beam.WorkspaceOutput.Buffer)) := none

private structure Notifier where
  logPolicy : LogPolicy
  sink : NotificationSink

private def notifierFor
    (state : ServerState)
    (admitted : AdmittedRequestContext)
    (notifications : NotificationSink) : Notifier :=
  let logPolicy :=
    match admitted with
    | .legacy => LogPolicy.legacy state.protocol
    | .modern context => LogPolicy.request context.logLevel?
  { logPolicy, sink := notifications }

private def Notifier.send (notifier : Notifier) (json : Json) : IO Unit :=
  notifier.sink.send .diagnostic json

private def Notifier.progress (notifier : Notifier) (json : Json) : IO Unit :=
  notifier.sink.send .replaceableProgress json

/-- Application effects supplied at the process boundary; no installation discovery lives here. -/
structure Options where
  resolveRuntime : Beam.Runtime.Admission → System.FilePath → IO (Except RpcError Beam.Runtime.Description) :=
    fun _ _ => pure <| .error <| runtimeSetupError runtimeSetupGuidance
  /-- Read-only reuse admission against the workspace's retained installation member. -/
  admitRuntime : Beam.Runtime.Admission → System.FilePath → Beam.Runtime.Description →
      IO (Except RpcError Unit) :=
    fun _ _ _ => pure <| .error <| runtimeSetupError "runtime reuse policy is not configured"
  identity : IO Beam.Version.Identity := pure {
    name := Beam.Version.mcpServerName
    mcpProtocol? := some Beam.Version.mcpProtocolVersion
  }
  eviction : Beam.Mcp.EvictionPolicy := {}
  /-- Starts each runtime's Lean server; cases substitute an in-memory backend. -/
  launchBackend : Beam.Broker.BackendLauncher := Beam.Broker.spawnBackend
  /-- How long a tool call without a progress token runs before its one "still working" notice. -/
  statusDelayMs : Nat := 2000

def Internal.traceEnabled (envName : String) : IO Bool := do
  match ← IO.getEnv envName with
  | some value => pure (!value.isEmpty && value != "0")
  | none => pure false

def Internal.traceMcp (message : String) : IO Unit := do
  if ← Internal.traceEnabled "LEAN_BEAM_MCP_TRACE" then
    let now ← IO.monoNanosNow
    IO.eprintln s!"lean-beam-mcp trace {now}: {message}"

private structure ProgressState where
  nextProgress : Nat := 0
  lastFileProgress : Option Beam.Broker.SyncFileProgress := none
  setupUpdates : Nat := 0

private structure ProgressEmitter where
  progressToken : Json
  state : Std.Mutex ProgressState
  emitNotification : Json → IO Unit

private def fileProgressUpdateStride : Nat :=
  25

private def setupProgressUpdateStride : Nat :=
  10

private def toolTarget (tool : ToolName) (path? : Option String) : String :=
  match path? with
  | some path => s!"{tool.key} on {path}"
  | none => tool.key

private def fileProgressMessage
    (tool : ToolName)
    (path? : Option String)
    (progress : Beam.Broker.SyncFileProgress) : String :=
  let action := if progress.done then "processed" else "processing"
  s!"{tool.key}: {action} {path?.getD "the Lean file"} " ++
    s!"({Beam.Broker.SyncFileProgress.displayDetails progress})"

private def shouldEmitFileProgress
    (last? : Option Beam.Broker.SyncFileProgress)
    (progress : Beam.Broker.SyncFileProgress) : Bool :=
  match last? with
  | none => true
  | some last =>
      !last.done &&
        (progress.done || progress.updates >= last.updates + fileProgressUpdateStride)

private def ProgressEmitter.create?
    (progressToken? : Option Json)
    (emitNotification : Json → IO Unit)
    (initialProgress : Nat := 0) : IO (Option ProgressEmitter) := do
  match progressToken? with
  | none => pure none
  | some progressToken =>
      pure <| some {
        progressToken
        state := ← Std.Mutex.new { nextProgress := initialProgress }
        emitNotification
      }

private def ProgressEmitter.emit
    (emitter : ProgressEmitter)
    (message : String)
    (total? : Option Nat := none) : IO Unit := do
  emitter.state.atomically do
    let current ← get
    let next := current.nextProgress + 1
    set { current with nextProgress := next }
    emitter.emitNotification <| progressNotification emitter.progressToken next (some message) total?

private def ProgressEmitter.emitFileProgress
    (emitter : ProgressEmitter)
    (tool : ToolName)
    (path? : Option String)
    (fileProgress : Beam.Broker.SyncFileProgress) : IO Unit := do
  emitter.state.atomically do
    let current ← get
    if shouldEmitFileProgress current.lastFileProgress fileProgress then
      let next := current.nextProgress + 1
      set { current with
        nextProgress := next
        lastFileProgress := some fileProgress
      }
      emitter.emitNotification <|
        progressNotification emitter.progressToken next
          (some <| fileProgressMessage tool path? fileProgress)

private def ProgressEmitter.emitSetupProgress
    (emitter : ProgressEmitter)
    (message : String) : IO Unit := do
  emitter.state.atomically do
    let current ← get
    let setupUpdates := current.setupUpdates + 1
    let shouldEmit := setupUpdates == 1 || setupUpdates % setupProgressUpdateStride == 0
    if shouldEmit then
      let next := current.nextProgress + 1
      set { current with setupUpdates, nextProgress := next }
      emitter.emitNotification <|
        progressNotification emitter.progressToken next (some message)
    else
      set { current with setupUpdates }

private def emitProgress?
    (progress? : Option ProgressEmitter)
    (message : String)
    (total? : Option Nat := none) : IO Unit := do
  match progress? with
  | some progress => progress.emit message total?
  | none => pure ()

private def diagnosticLogLevel : Option Lean.Lsp.DiagnosticSeverity → LogLevel
  | some .error => .error
  | some .warning => .warning
  | some .information => .info
  | some .hint => .debug
  | none => .info

inductive Internal.StreamDiagnosticProjection where
  | setupStatus (message : String)
  | diagnostic
  deriving BEq, Repr

/-- Classify and format one broker diagnostic for the MCP reporting surface. -/
def Internal.projectStreamDiagnostic
    (tool : ToolName)
    (path? : Option String)
    (diagnostic : Beam.Broker.StreamDiagnostic) : Internal.StreamDiagnosticProjection :=
  if Beam.Broker.isLakeSetupFileProgressStreamDiagnostic diagnostic then
    let detail := diagnostic.message.trimAscii.toString
    .setupStatus s!"{toolTarget tool path?}: preparing Lean dependencies — {detail}"
  else
    .diagnostic

private def Notifier.couldEmitNotice (notifier : Notifier) : Bool :=
  notifier.logPolicy.mayAllow .notice

private def Notifier.emitLogNotification
    (notifier : Notifier)
    (level : LogLevel)
    (notification : Json) : IO Unit := do
  match ← notifier.logPolicy.minimumLogLevel? with
  | some minimum =>
      if minimum.allows level then
        notifier.send notification
  | none => pure ()

private def Notifier.emitLog
    (notifier : Notifier)
    (level : LogLevel)
    (logger : String)
    (data : Json) : IO Unit :=
  notifier.emitLogNotification level <| logMessageNotification level logger data

private def emitDiagnosticLog
    (notifier : Notifier)
    (diagnostic : Beam.Broker.StreamDiagnostic) : IO Unit := do
  let level := diagnosticLogLevel diagnostic.severity?
  notifier.emitLog level "lean.diagnostic" (Beam.Output.diagnosticJson diagnostic)

private def emitToolStatusLog
    (notifier : Notifier)
    (status : ToolStatus) : IO Unit :=
  notifier.emitLogNotification .notice <| toolStatusNotification status

private structure RequestStatusState where
  finished : Bool := false
  emitted : Bool := false

private structure RequestStatusEmitter where
  requestId : RequestId
  tool : ToolName
  path? : Option String
  state : Std.Mutex RequestStatusState
  timer : Std.Internal.UV.Timer
  emitStatus : ToolStatus → IO Unit

private def requestStatusProgressHint : String :=
  "For detailed live updates, pass tools/call params._meta.progressToken."

private def RequestStatusEmitter.emitOnce
    (emitter : RequestStatusEmitter)
    (statusState : ToolStatusState)
    (message : String) : IO Unit := do
  let emitted ← emitter.state.atomically do
    let current ← get
    if !current.finished && !current.emitted then
      set { current with emitted := true }
      emitter.emitStatus {
        requestId := emitter.requestId
        tool := emitter.tool.key
        state := statusState
        message
        path? := emitter.path?
        progressHint? := some requestStatusProgressHint
      }
      pure true
    else
      pure false
  if emitted then
    Std.Internal.UV.Timer.stop emitter.timer

private def RequestStatusEmitter.finish (emitter : RequestStatusEmitter) : IO Unit := do
  try
    emitter.state.atomically do
      modify fun current => { current with finished := true }
  finally
    Std.Internal.UV.Timer.stop emitter.timer

private def RequestStatusEmitter.create
    (notifier : Notifier)
    (delayMs : Nat)
    (requestId : RequestId)
    (tool : ToolName)
    (path? : Option String) : IO RequestStatusEmitter := do
  let timer ← Std.Internal.UV.Timer.mk delayMs.toUInt64 false
  try
    let emitter : RequestStatusEmitter := {
      requestId
      tool
      path?
      state := ← Std.Mutex.new {}
      timer
      emitStatus := emitToolStatusLog notifier
    }
    let timerResult ← timer.next
    IO.chainTask timerResult.result? fun
      | some () => emitter.emitOnce .running s!"{toolTarget tool path?} is still working."
      | none => pure ()
    pure emitter
  catch err =>
    try
      Std.Internal.UV.Timer.stop timer
    catch _ =>
      pure ()
    throw err

private def toolPath? (arguments : Json) : Option String :=
  (arguments.getObjValAs? String "path").toOption

private def decodeDropWorkspaceDescriptor
    (arguments : Json) : Except OutputError Beam.Workspace.Descriptor := do
  let descriptor ←
    match Beam.Workspace.decodeDescriptorField arguments with
    | .ok descriptor => pure descriptor
    | .error err => throw <| OutputError.invalidInput err
  unless (System.FilePath.mk descriptor.root).isAbsolute do
    throw <| OutputError.invalidInput "workspace root must be an absolute path"
  pure descriptor

structure Internal.PreDispatchReporter where
  initialProgress : Nat := 0
  stop : IO Unit

def Internal.PreDispatchReporter.finish
    (reporter : Internal.PreDispatchReporter) : IO Unit :=
  reporter.stop

/-- Report liveness before a request enters a transport-level wait. -/
def Internal.createPreDispatchReporter?
    (state : ServerState)
    (opts : Options)
    (requestId : RequestId)
    (admitted : AdmittedRequestContext)
    (params : CallToolParams)
    (notifications : NotificationSink) : IO (Option Internal.PreDispatchReporter) := do
  match params.name.validateInputFields params.arguments with
  | .error _ => return none
  | .ok () => pure ()
  match decodeDropWorkspaceDescriptor params.arguments with
  | .error _ => return none
  | .ok _ => pure ()
  let notifier := notifierFor state admitted notifications
  match params.progressToken? with
  | some progressToken =>
      notifier.progress <| progressNotification progressToken 1
        (some s!"{params.name.key}: preparing workspace eviction")
      pure <| some { initialProgress := 1, stop := pure () }
  | none =>
      unless notifier.couldEmitNotice do
        return none
      let emitter ← RequestStatusEmitter.create notifier opts.statusDelayMs requestId params.name
        (toolPath? params.arguments)
      pure <| some { stop := emitter.finish }

private structure CallReporter where
  tool : ToolName
  path? : Option String
  progress? : Option ProgressEmitter
  status? : Option RequestStatusEmitter

private def CallReporter.create
    (notifier : Notifier)
    (statusDelayMs : Nat)
    (requestId : RequestId)
    (params : CallToolParams)
    (progress? : Option ProgressEmitter) : IO CallReporter := do
  let path? := toolPath? params.arguments
  let status? ←
    match progress? with
    | some _ => pure none
    | none =>
        if notifier.couldEmitNotice then
          some <$> RequestStatusEmitter.create notifier statusDelayMs requestId params.name path?
        else
          pure none
  pure { tool := params.name, path?, progress?, status? }

private def CallReporter.emitPreparing (reporter : CallReporter) : IO Unit := do
  match reporter.progress? with
  | some progress =>
      progress.emit s!"{toolTarget reporter.tool reporter.path?}: preparing the Lean workspace"
  | none => pure ()

private def CallReporter.emitFileProgress
    (reporter : CallReporter)
    (fileProgress : Beam.Broker.SyncFileProgress) : IO Unit := do
  match reporter.progress? with
  | some progress => progress.emitFileProgress reporter.tool reporter.path? fileProgress
  | none => pure ()

private def CallReporter.emitSetupStatus
    (reporter : CallReporter)
    (message : String) : IO Unit := do
  match reporter.progress?, reporter.status? with
  | some progress, _ =>
      progress.emitSetupProgress message
  | none, some status =>
      status.emitOnce .preparingDependencies message
  | none, none => pure ()

private def CallReporter.finish (reporter : CallReporter) : IO Unit := do
  match reporter.status? with
  | some status => status.finish
  | none => pure ()

private def createRuntimeWithConfig
    (workspaceId : Beam.Broker.WorkspaceId)
    (config : Beam.Broker.BrokerConfig)
    (launchBackend : Beam.Broker.BackendLauncher) :
    IO (Except RpcError Beam.Broker.ServerRuntime) := do
  try
    pure <| .ok (← Beam.Broker.ServerRuntime.create config workspaceId (launchBackend := launchBackend))
  catch e =>
    pure <| .error <| runtimeSetupError e.toString

private def freshWorkspace (state : ServerState) (root : System.FilePath)
    (description : Beam.Runtime.Description) : IO Internal.OwnedWorkspace := do
  let serial ← state.nextWorkspaceInstance.get
  state.nextWorkspaceInstance.set (serial + 1)
  let now ← IO.monoNanosNow
  pure { root, description, serial, lastActivityNanos := now }

private def cancelledBeforeDispatch : RpcError :=
  RpcError.invalidRequest "request was cancelled before broker dispatch"

private def releaseWorkspaceActivity
    (state : ServerState)
    (workspaceId : Beam.Broker.WorkspaceId)
    (serial : Nat) : IO Unit := do
  let now ← IO.monoNanosNow
  state.runtime.atomically do
    match ← get with
    | .active (some current) =>
        if let some workspace := current.workspaces[workspaceId]? then
          if workspace.serial == serial then
            let updated := { workspace with
              inFlight := workspace.inFlight - 1
              lastActivityNanos := now
            }
            set (Internal.RuntimeState.active (some { current with
              workspaces := current.workspaces.insert workspaceId updated }))
    | .active none | .closed _ => pure ()

/-- Automatic eviction has no requesting client, so its failures go to the server's stderr log. -/
def Internal.reportEvictionFailure (root : System.FilePath) (detail : String) : IO Unit := do
  try
    IO.eprintln s!"lean-beam-mcp: automatic eviction of workspace {root} failed: {detail}"
  catch _ =>
    pure ()

private def executeEvictionClaims
    (state : ServerState)
    (claims : Array Internal.EvictionClaim) : IO Unit := do
  for claim in claims do
    try
      Internal.traceMcp s!"evicting idle workspace id={claim.workspaceId} serial={claim.serial}"
      match ← claim.broker.dropWorkspace claim.workspaceId with
      | .ok _ => pure ()
      | .error failure => Internal.reportEvictionFailure claim.root failure.error.message
    catch error =>
      Internal.reportEvictionFailure claim.root error.toString
    finally
      state.runtime.atomically do
        match ← get with
        | .active (some current) =>
            if current.workspaces[claim.workspaceId]?.any (·.serial == claim.serial) then
              set (Internal.RuntimeState.active (some { current with
                workspaces := current.workspaces.erase claim.workspaceId }))
        | .active none | .closed _ => pure ()
      claim.done.resolve ()

/-- Evict all idle workspaces whose last activity is older than `idleTimeoutNanos`. -/
def ServerState.evictIdleWorkspaces (state : ServerState) (idleTimeoutNanos : Nat) : IO Nat := do
  if idleTimeoutNanos == 0 then return 0
  let now ← IO.monoNanosNow
  let claims : Array Internal.EvictionClaim ← state.runtime.atomically do
    match ← get with
    | .closed _ | .active none => return #[]
    | .active (some current) =>
        let mut workspaces := current.workspaces
        let mut claims : Array Internal.EvictionClaim := #[]
        for (wsId, ws) in current.workspaces.toList do
          if ws.inFlight == 0 && ws.evicting?.isNone &&
              now >= ws.lastActivityNanos && now - ws.lastActivityNanos >= idleTimeoutNanos then
            let done ← IO.Promise.new
            workspaces := workspaces.insert wsId { ws with evicting? := some done }
            claims := claims.push {
              workspaceId := wsId, root := ws.root, serial := ws.serial, broker := current.broker, done }
        if !claims.isEmpty then
          set (Internal.RuntimeState.active (some { current with workspaces }))
        return claims
  executeEvictionClaims state claims
  return claims.size

def Internal.claimExcessIdleWorkspaces
    (broker : Beam.Broker.ServerRuntime)
    (workspaces : Std.HashMap Beam.Broker.WorkspaceId Internal.OwnedWorkspace)
    (keepWorkspaceId : Beam.Broker.WorkspaceId)
    (maxWorkspaces : Nat) :
    IO (Std.HashMap Beam.Broker.WorkspaceId Internal.OwnedWorkspace × Array Internal.EvictionClaim) := do
  if maxWorkspaces == 0 || workspaces.size <= maxWorkspaces then
    return (workspaces, #[])
  let excess := workspaces.size - maxWorkspaces
  let candidates := workspaces.toList
    |>.filter (fun (wsId, ws) => wsId != keepWorkspaceId && ws.inFlight == 0 && ws.evicting?.isNone)
    |>.toArray
    |>.qsort (fun a b => a.2.lastActivityNanos < b.2.lastActivityNanos)
  let mut workspaces := workspaces
  let mut claims : Array Internal.EvictionClaim := #[]
  for (wsId, ws) in candidates do
    if claims.size >= excess then break
    let done ← IO.Promise.new
    workspaces := workspaces.insert wsId { ws with evicting? := some done }
    claims := claims.push { workspaceId := wsId, root := ws.root, serial := ws.serial, broker, done }
  return (workspaces, claims)

partial def Internal.ensureRuntimeForWorkspace
    (state : ServerState)
    (opts : Options)
    (workspaceId : Beam.Broker.WorkspaceId)
    (root : System.FilePath)
    (isCancelled : IO Bool) : IO (Except RpcError (Beam.Broker.ServerRuntime × System.FilePath × Nat)) := do
  let maxOpenDocs? := if opts.eviction.maxOpenDocs > 0 then some opts.eviction.maxOpenDocs else none
  -- Only creation mutates the owned runtime. Reuse captures an immutable admission candidate.
  let candidate : Except RpcError (Sum (IO.Promise Unit) (Beam.Broker.ServerRuntime × Internal.OwnedWorkspace × Bool × Array Internal.EvictionClaim)) ←
      state.runtime.atomically do
      if ← isCancelled then return .error cancelledBeforeDispatch
      match ← get with
      | .closed _ => return .error runtimeClosedError
      | .active (some runtime) =>
          if let some workspace := runtime.workspaces[workspaceId]? then
            if let some done := workspace.evicting? then
              return .ok (.inl done)
            unless workspace.root == root do
              return .error <| RpcError.invalidRequest
                s!"workspace '{workspaceId}' is already initialized for {workspace.root}, not {root}"
            return .ok (.inr (runtime.broker, workspace, true, #[]))
          let context : Beam.Runtime.Admission := { isCancelled }
          let description ← match ← opts.resolveRuntime context root with
            | .ok description => pure description
            | .error error => return .error error
          if ← isCancelled then return .error cancelledBeforeDispatch
          match ← runtime.broker.initWorkspaceWithConfig workspaceId (.ofRuntime root description maxOpenDocs?) (some .set) with
          | .error failure => return .error <| RpcError.invalidRequest failure.error.message
          | .ok _ =>
              let workspace ← freshWorkspace state root description
              let inserted := runtime.workspaces.insert workspaceId workspace
              let (workspaces, lruClaims) ← Internal.claimExcessIdleWorkspaces runtime.broker inserted workspaceId opts.eviction.maxWorkspaces
              set (Internal.RuntimeState.active (some { runtime with workspaces }))
              return .ok (.inr (runtime.broker, workspace, false, lruClaims))
      | .active none =>
          let context : Beam.Runtime.Admission := { isCancelled }
          let description ← match ← opts.resolveRuntime context root with
            | .ok description => pure description
            | .error error => return .error error
          if ← isCancelled then return .error cancelledBeforeDispatch
          match ← createRuntimeWithConfig workspaceId (.ofRuntime root description maxOpenDocs?)
              opts.launchBackend with
          | .error error => return .error error
          | .ok broker =>
              let workspace ← freshWorkspace state root description
              set (Internal.RuntimeState.active (some ({ broker, workspaces := ({} : Std.HashMap _ _).insert workspaceId workspace } : Internal.OwnedRuntime)))
              return .ok (.inr (broker, workspace, false, #[]))
  let (broker, captured, reused, lruClaims) ← match candidate with
    | .error error => return .error error
    | .ok (.inl evictingDone) =>
        let _ ← IO.wait evictingDone.result?
        return ← Internal.ensureRuntimeForWorkspace state opts workspaceId root isCancelled
    | .ok (.inr candidate) => pure candidate
  if !lruClaims.isEmpty then
    executeEvictionClaims state lruClaims
  if reused then
    let context : Beam.Runtime.Admission := { isCancelled }
    match ← opts.admitRuntime context root captured.description with
    | .error error => return .error error
    | .ok () => pure ()
  if ← isCancelled then return .error cancelledBeforeDispatch
  -- A direct server caller may drop/recreate while local admission is in progress.
  -- Stdio additionally orders control operations using its existing stream fences.
  let now ← IO.monoNanosNow
  let committed : Except RpcError (Sum (IO.Promise Unit) (Beam.Broker.ServerRuntime × System.FilePath × Nat)) ←
      state.runtime.atomically do
    let current ← match ← get with
      | .closed _ => return .error runtimeClosedError
      | .active none =>
          return .error <| RpcError.invalidRequest "workspace was dropped during runtime admission; retry"
      | .active (some current) => pure current
    let some workspace := current.workspaces[workspaceId]?
      | return .error <| RpcError.invalidRequest "workspace was dropped during runtime admission; retry"
    if let some done := workspace.evicting? then
      return .ok (.inl done)
    unless workspace.serial == captured.serial do
      return .error <| RpcError.invalidRequest "workspace was replaced during runtime admission; retry"
    let active := { workspace with
      inFlight := workspace.inFlight + 1
      lastActivityNanos := now
    }
    set (Internal.RuntimeState.active (some { current with
      workspaces := current.workspaces.insert workspaceId active }))
    pure <| .ok (.inr (broker, root, captured.serial))
  match committed with
  | .error error => return .error error
  | .ok (.inl evictingDone) =>
      let _ ← IO.wait evictingDone.result?
      Internal.ensureRuntimeForWorkspace state opts workspaceId root isCancelled
  | .ok (.inr result) => pure (.ok result)

private def workspaceErrorToOutputError (err : Beam.Workspace.RootError) : OutputError :=
  OutputError.invalidInput err.message

structure Internal.ResolvedWorkspace where
  descriptor : Beam.Workspace.Descriptor
  root : System.FilePath
  workspaceId : Beam.Broker.WorkspaceId

private def resolveWorkspace (arguments : Json) : IO (Except OutputError Internal.ResolvedWorkspace) := do
  let descriptor ←
    match Beam.Workspace.decodeDescriptorField arguments with
    | .ok descriptor => pure descriptor
    | .error err => return .error <| OutputError.invalidInput err
  match ← Beam.Lean.Workspace.resolveRoot descriptor.root with
  | .error err => pure <| .error <| workspaceErrorToOutputError err
  | .ok root =>
      let descriptor := Beam.Workspace.Descriptor.ofRoot root
      pure <| .ok { descriptor, root, workspaceId := descriptor.cacheKey }

/--
Resolve a workspace descriptor for cache eviction without requiring the project to remain usable.

Existing paths are canonicalized even after their Lean project markers disappear. Missing paths
fall back to lexical normalization, so the canonical descriptor echoed by an earlier successful
request remains sufficient to evict or idempotently re-evict its cache.
-/
private def resolveWorkspaceForDrop
    (arguments : Json) : IO (Except OutputError Internal.ResolvedWorkspace) := do
  let descriptor ←
    match decodeDropWorkspaceDescriptor arguments with
    | .ok descriptor => pure descriptor
    | .error err => return .error err
  let rootPath := System.FilePath.mk descriptor.root
  let root ←
    try
      Beam.resolveExistingPath rootPath
    catch _ =>
      pure rootPath.normalize
  let descriptor := Beam.Workspace.Descriptor.ofRoot root
  pure <| .ok { descriptor, root, workspaceId := descriptor.cacheKey }

def Internal.handleDropWorkspace
    (state : ServerState)
    (workspace : Internal.ResolvedWorkspace) : IO (Except RpcError Json) := do
  let captured : Except RpcError (Option (Beam.Broker.ServerRuntime × Option Nat)) ←
      state.runtime.atomically do
    match ← get with
    | .closed _ => pure (.error runtimeClosedError)
    | .active none => pure (.ok none)
    | .active (some runtime) =>
        pure <| .ok <| some (runtime.broker, runtime.workspaces[workspace.workspaceId]?.map (·.serial))
  let runtime? ← match captured with
    | .error error => return .error error
    | .ok runtime? => pure runtime?
  let some (broker, serial?) := runtime?
    | return .ok <| callToolDropResult false (some "notFound")
  try
    -- Detached-session cleanup can block. It must not retain the lock needed to close admission
    -- and detach the runtime, including teardown of every other workspace after EOF.
    match ← broker.dropWorkspace workspace.workspaceId with
    | .ok dropped =>
        pure <| .ok <| callToolDropResult dropped.dropped dropped.reason?
    | .error failure =>
        pure <| .ok <| callToolErrorResult (OutputError.fromControlFailure failure) (some workspace.root)
  finally
    -- Removal commits before cleanup, which may throw. Serials are allocated by ServerState and
    -- never reused. Reconcile only that captured instance; late cleanup must neither erase a
    -- recreated workspace nor reopen a closed session.
    if let some serial := serial? then
      if (← broker.workspaceRoot? workspace.workspaceId).isNone then
        state.runtime.atomically do
          match ← get with
          | .active (some current) =>
              if current.workspaces[workspace.workspaceId]?.any (·.serial == serial) then
                set (Internal.RuntimeState.active (some { current with
                  workspaces := current.workspaces.erase workspace.workspaceId }))
          | .active none | .closed _ => pure ()

private def serverIdentity
    (opts : Options)
    (activeRoot? : Option System.FilePath := none)
    (runtimeActive? : Option Bool := none) : IO Beam.Version.Identity := do
  pure { (← opts.identity) with
    activeRoot? := activeRoot?.map (·.toString)
    runtimeActive?
  }

def Internal.serverVersionText (opts : Options) : IO String := do
  pure (← serverIdentity opts).text

private def handleBeamVersion
    (state : ServerState)
    (opts : Options) : IO Json := do
  let identity ← serverIdentity opts none (some (← Internal.serverRuntime? state).isSome)
  pure <| callToolVersionResult identity

private def brokerRequestForTool
    (workspaceId : Beam.Broker.WorkspaceId)
    (params : CallToolParams)
    (clientRequestId : String) : Except String (Beam.Broker.Request × Beam.Lean.Presentation) := do
  match params.name with
  | .leanOperation operation => do
      let (req, presentation) ← leanOperationDecode operation workspaceId params.arguments
      pure ({ req with clientRequestId? := some clientRequestId }, presentation)
  | _ =>
      throw s!"{params.name.key} is handled locally and does not map to a Lean broker request"

def Internal.handleToolCall
    (state : ServerState)
    (opts : Options)
    (brokerClientRequestId : String)
    (beforeDispatch : Beam.Broker.RequestHandle → IO Bool)
    (req : Request)
    (admitted : AdmittedRequestContext)
    (parsedParams : Except String CallToolParams)
    (notifications : NotificationSink)
    (initialProgress : Nat := 0)
    (isCancelled : IO Bool := pure false) : IO (Except RpcError Json) := do
  let notifier := notifierFor state admitted notifications
  let params ←
    match parsedParams with
    | .ok params => pure params
    | .error err => return .error <| RpcError.invalidParams err
  let progress? ← ProgressEmitter.create? params.progressToken? notifier.progress initialProgress
  Internal.traceMcp
    s!"tools/call start id={req.id.label} tool={params.name.key} progressToken={params.progressToken?.isSome}"
  match params.name.validateInputFields params.arguments with
  | .error err =>
      return .ok <| callToolErrorResult <| OutputError.invalidInput err
  | .ok () => pure ()
  if params.name == .leanDropWorkspace then
    let workspace ←
      match ← resolveWorkspaceForDrop params.arguments with
      | .ok workspace => pure workspace
      | .error err => return .ok <| callToolErrorResult err
    if initialProgress == 0 then
      emitProgress? progress? s!"{params.name.key}: preparing workspace eviction"
    let result ← Internal.handleDropWorkspace state workspace
    Internal.traceMcp
      s!"tools/call workspace drop complete id={req.id.label} tool={params.name.key}"
    return result
  if params.name == .beamVersion then
    let result ← handleBeamVersion state opts
    Internal.traceMcp s!"tools/call version complete id={req.id.label} tool={params.name.key}"
    return .ok result
  let workspace ←
    match ← resolveWorkspace params.arguments with
    | .ok workspace => pure workspace
    | .error err =>
        return .ok <| callToolErrorResult err
  Internal.traceMcp
    s!"tools/call workspace resolved id={req.id.label} root={workspace.root}"
  let (brokerReq, presentation) ←
    match brokerRequestForTool workspace.workspaceId params brokerClientRequestId with
    | .ok decoded => pure decoded
    | .error err =>
        Internal.traceMcp s!"tools/call invalid input id={req.id.label} tool={params.name.key} error={err}"
        return .ok <| callToolErrorResult <| OutputError.invalidInput err
  let output? ←
    if notifier.logPolicy.mayAllow .info then
      match notifications.attachWorkspaceOutput? with
      | some attach =>
          match ← attach { requestId := req.id, tool := params.name.key, policy := notifier.logPolicy } with
          | .ok buffer => pure (some buffer)
          | .error err => return .error err
      | none => pure none
    else pure none
  let reporter ← CallReporter.create notifier opts.statusDelayMs req.id params progress?
  try
    reporter.emitPreparing
    let (runtime, root, workspaceSerial) ←
      match ← Internal.ensureRuntimeForWorkspace state opts workspace.workspaceId workspace.root isCancelled with
      | .ok runtimeAndRoot =>
          Internal.traceMcp s!"tools/call runtime ready id={req.id.label} tool={params.name.key}"
          pure runtimeAndRoot
      | .error err =>
          Internal.traceMcp s!"tools/call runtime failed id={req.id.label} tool={params.name.key}"
          return .error err
    try
      let emitDiagnostic : Beam.Broker.StreamDiagnostic → IO Unit := fun diagnostic =>
        match Internal.projectStreamDiagnostic reporter.tool reporter.path? diagnostic with
        | .setupStatus message => reporter.emitSetupStatus message
        | .diagnostic => emitDiagnosticLog notifier diagnostic
      let emitBrokerProgress? : Option (Beam.Broker.SyncFileProgress → IO Unit) :=
        reporter.progress?.map fun _ => reporter.emitFileProgress
      Internal.traceMcp s!"tools/call dispatch broker id={req.id.label} tool={params.name.key}"
      let bindCurrentWorkspace : Beam.Broker.RequestHandle → IO Bool := fun handle => do
        -- Check again after broker admission. A subsequent drop cancels that exact broker handle.
        let current ← state.runtime.atomically do
          pure <| (← get).owned?.any fun runtime =>
            runtime.workspaces[workspace.workspaceId]?.any (·.serial == workspaceSerial)
        if current then beforeDispatch handle else pure false
      let brokerResp ← runtime.dispatchRequestWithHandle brokerReq bindCurrentWorkspace
        (emitProgress? := emitBrokerProgress?)
        (emitDiagnostic? := some emitDiagnostic)
        (output? := output?)
      Internal.traceMcp
        s!"tools/call broker returned id={req.id.label} tool={params.name.key} ok={brokerResp.ok}"
      match normalizeBrokerResponseForRequest brokerReq brokerResp (some root) with
      | .ok result =>
          Internal.traceMcp s!"tools/call response ready id={req.id.label} tool={params.name.key}"
          pure <| .ok <| callToolProjectedResult result presentation
      | .error err =>
          Internal.traceMcp s!"tools/call tool error id={req.id.label} tool={params.name.key}"
          pure <| .ok <| callToolErrorResult err (some root)
    finally
      releaseWorkspaceActivity state workspace.workspaceId workspaceSerial
  finally
    try reporter.finish
    finally
      if let some output := output? then output.seal

private def handleReadyOperationRequest
    (state : ServerState)
    (opts : Options)
    (brokerClientRequestId : String)
    (req : Request)
    (admitted : AdmittedRequestContext)
    (notifications : NotificationSink) : IO Json := do
  let era := admitted.era
  match req.method with
  | "tools/list" =>
      match admitted with
      | .modern _ =>
          match validateToolsListParams req.params? with
          | .error err => return errorResponse req.id (RpcError.invalidParams err)
          | .ok () => pure ()
      | .legacy =>
          match validateLegacyToolsListParams req.params? with
          | .error err => return errorResponse req.id (RpcError.invalidParams err)
          | .ok () => pure ()
      let result :=
        match admitted with
        | .legacy => toolsListResult
        | .modern _ => modernToolsListResult
      pure <| successResponseForEra era req.id result
  | "tools/call" =>
      let parsedParams := parseCallToolParams req.params?
      match ← Internal.handleToolCall state opts brokerClientRequestId
          (fun _ => pure true) req admitted parsedParams notifications with
      | .ok result => pure <| successResponseForEra era req.id result
      | .error err => pure <| errorResponse req.id err
  | method =>
      pure <| errorResponse req.id (RpcError.methodNotFound method)

private def protocolFamilyConflict (active requested : String) : RpcError :=
  RpcError.invalidRequest
    s!"MCP transport already selected the {active} protocol family; {requested} traffic is not allowed"

private def missingModernRequestMetadata : RpcError :=
  RpcError.invalidParams
    "modern MCP requests require _meta.io.modelcontextprotocol/protocolVersion and _meta.io.modelcontextprotocol/clientCapabilities"

private def requestEraForState
    (current : ProtocolState)
    (evidence : RequestProtocolEvidence) : Except RpcError RequestEra :=
  match evidence with
  | .legacyInitialize => .ok .legacy
  | .modern context => .ok <| .modern context
  | .unmarked =>
      match current with
      | .modern => .error missingModernRequestMetadata
      | .undecided | .legacy _ => .ok .legacy

def Internal.compatibleProtocolRequest
    (current : ProtocolState)
    (evidence : RequestProtocolEvidence) : Except RpcError (ProtocolState × RequestEra) := do
  let era ← requestEraForState current evidence
  match current, era with
  | .legacy _, .modern _ =>
      .error <| protocolFamilyConflict "legacy" "modern"
  | .modern, .legacy =>
      .error <| protocolFamilyConflict "modern" "legacy"
  | _, _ => .ok (current, era)

def Internal.operationProtocolRequest
    (current : ProtocolState)
    (evidence : RequestProtocolEvidence) : Except RpcError (ProtocolState × AdmittedRequestContext) := do
  let (_, era) ← compatibleProtocolRequest current evidence
  match current, era with
  | .undecided, .modern context => .ok (.modern, .modern context)
  | .modern, .modern context => .ok (.modern, .modern context)
  | .undecided, .legacy =>
      .error <| RpcError.invalidRequest "initialize must complete before MCP operation requests"
  | .legacy legacy, .legacy =>
      match legacy.phase with
      | .awaitingInitialized =>
          .error <| RpcError.invalidRequest
            "notifications/initialized is required before MCP operation requests"
      | .ready => .ok (.legacy legacy, .legacy)
  | .legacy _, .modern _ => .error <| protocolFamilyConflict "legacy" "modern"
  | .modern, .legacy => .error <| protocolFamilyConflict "modern" "legacy"

private def applyProtocolTransition
    (state : ServerState)
    (transition : ProtocolState → Except RpcError (ProtocolState × α)) : IO (Except RpcError α) :=
  state.protocol.atomically do
    match transition (← get) with
    | .error err => pure <| .error err
    | .ok (next, result) =>
        set next
        pure <| .ok result

def Internal.admitCompatibleRequest
    (state : ServerState)
    (evidence : RequestProtocolEvidence) : IO (Except RpcError RequestEra) :=
  applyProtocolTransition state (Internal.compatibleProtocolRequest · evidence)

def Internal.admitOperationRequest
    (state : ServerState)
    (evidence : RequestProtocolEvidence) : IO (Except RpcError AdmittedRequestContext) :=
  applyProtocolTransition state (Internal.operationProtocolRequest · evidence)

def Internal.initializeLegacyProtocol : ProtocolState → Except RpcError (ProtocolState × Unit)
  | .undecided => .ok (.legacy {}, ())
  | .legacy _ => .error <| RpcError.invalidRequest "initialize has already completed"
  | .modern => .error <| protocolFamilyConflict "modern" "legacy"

def Internal.markLegacyInitialized : ProtocolState → ProtocolState
  | .legacy legacy => .legacy { legacy with phase := .ready }
  | current => current

def Internal.setLegacyLogLevel (level : LogLevel) :
    ProtocolState → Except RpcError (ProtocolState × Unit)
  | .legacy legacy => .ok (.legacy { legacy with logLevel := level }, ())
  | .undecided =>
      .error <| RpcError.invalidRequest "initialize must complete before MCP logging requests"
  | .modern => .error <| protocolFamilyConflict "modern" "legacy"

private def legacyProtocolState? (state : ServerState) : IO (Option LegacyProtocolState) :=
  state.protocol.atomically do
    match ← get with
    | .legacy legacy => pure <| some legacy
    | .undecided | .modern => pure none

private def handleSetLogLevel
    (state : ServerState)
    (req : Request) : IO Json := do
  match parseSetLogLevelParams req.params? with
  | .ok level =>
      let updated ← applyProtocolTransition state (Internal.setLegacyLogLevel level)
      match updated with
      | .ok () => pure <| successResponse req.id (Json.mkObj [])
      | .error err => pure <| errorResponse req.id err
  | .error err =>
      pure <| errorResponse req.id (RpcError.invalidParams err)

def Internal.handleRequestForProtocol
    (state : ServerState)
    (opts : Options)
    (req : Request)
    (evidence : RequestProtocolEvidence)
    (notifications : NotificationSink := {}) : IO Json := do
  let brokerClientRequestId := s!"mcp:sync:{req.id.label}"
  let era ←
    match ← Internal.admitCompatibleRequest state evidence with
    | .error err => return errorResponse req.id err
    | .ok era => pure era
  match req.method with
  | "initialize" =>
      match era with
      | .modern _ =>
          pure <| errorResponse req.id (RpcError.methodNotFound req.method)
      | .legacy =>
          match parseLegacyInitializeParams req.params? with
          | .error err => pure <| errorResponse req.id (RpcError.invalidParams err)
          | .ok _ =>
              match ← applyProtocolTransition state Internal.initializeLegacyProtocol with
              | .ok () => pure <| successResponse req.id initializeResult
              | .error err => pure <| errorResponse req.id err
  | "server/discover" =>
      match validateDiscoverParams req.params? with
      | .ok () => pure <| successResponseForEra era req.id discoverResult
      | .error err => pure <| errorResponse req.id (RpcError.invalidParams err)
  | "ping" =>
      match era with
      | .modern _ =>
          pure <| errorResponse req.id (RpcError.methodNotFound req.method)
      | .legacy =>
          match ← Internal.admitOperationRequest state evidence with
          | .error err => pure <| errorResponse req.id err
          | .ok _ =>
              match validateLegacyPingParams req.params? with
              | .ok () => pure <| successResponse req.id (Json.mkObj [])
              | .error err => pure <| errorResponse req.id (RpcError.invalidParams err)
  | "logging/setLevel" =>
      match era with
      | .modern _ =>
          pure <| errorResponse req.id (RpcError.methodNotFound req.method)
      | .legacy =>
          handleSetLogLevel state req
  | "tools/list" | "tools/call" =>
      match ← Internal.admitOperationRequest state evidence with
      | .error err => pure <| errorResponse req.id err
      | .ok admitted =>
          handleReadyOperationRequest
            state opts brokerClientRequestId req admitted notifications
  | method =>
      match era with
      | .modern _ =>
          pure <| errorResponse req.id (RpcError.methodNotFound method)
      | .legacy =>
          if (← legacyProtocolState? state).isNone then
            pure <| errorResponse req.id <|
              RpcError.invalidRequest "initialize must be the first MCP operation"
          else
            pure <| errorResponse req.id (RpcError.methodNotFound method)

def handleRequest
    (state : ServerState)
    (opts : Options)
    (req : Request)
    (notifications : NotificationSink := {}) : IO Json := do
  match req.protocolEvidence with
  | .ok evidence => Internal.handleRequestForProtocol state opts req evidence notifications
  | .error err => pure <| errorResponse req.id err

def handleNotification
    (state : ServerState)
    (notification : Notification) : IO Unit := do
  match notification.method with
  | "notifications/initialized" =>
      match validateInitializedParams notification.params? with
      | .error err => Internal.traceMcp s!"ignoring invalid notifications/initialized: {err}"
      | .ok () =>
          state.protocol.atomically (modify Internal.markLegacyInitialized)
  | _ => pure ()

def handleJson
    (state : ServerState)
    (opts : Options)
    (json : Json)
    (notifications : NotificationSink := {}) : IO (Option Json) := do
  match Incoming.fromJson? json with
  | .ok (.request req) =>
      pure <| some <| ← handleRequest state opts req notifications
  | .ok (.notification notification) =>
      handleNotification state notification
      pure none
  | .error err =>
      let id :=
        match RequestId.fromEnvelope? json with
        | some id => id.json
        | none => Json.null
      pure <| some <| errorResponse id (RpcError.invalidRequest err)

end Beam.Mcp.Server
