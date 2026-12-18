/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Lean
import Lean.Data.Lsp.Ipc
import Beam.LSP.Lib.NativeLib
import Lake.Util.NativeLib
import BeamTest.Fixture

open Lean
open Lean.Lsp
open Lean.JsonRpc
open Lean.Lsp.Ipc

namespace BeamTest.TestHarness

structure RequestOutcome where
  result? : Option Json := none
  errorCode? : Option String := none
  errorMessage : String := ""
  deriving Inhabited

def errorCodeName : ErrorCode → String
  | .parseError => "parseError"
  | .invalidRequest => "invalidRequest"
  | .methodNotFound => "methodNotFound"
  | .invalidParams => "invalidParams"
  | .internalError => "internalError"
  | .serverNotInitialized => "serverNotInitialized"
  | .unknownErrorCode => "unknownErrorCode"
  | .contentModified => "contentModified"
  | .requestCancelled => "requestCancelled"
  | .rpcNeedsReconnect => "rpcNeedsReconnect"
  | .workerExited => "workerExited"
  | .workerCrashed => "workerCrashed"

def decodePublishDiagnostics (params : Json) : IO PublishDiagnosticsParams := do
  match fromJson? params with
  | .ok diagnosticParam => pure <| Ipc.normalizePublishDiagnosticsParams diagnosticParam
  | .error inner => throw <| IO.userError s!"Cannot decode publishDiagnostics parameters\n{inner}"

/-- Run `act` against `child`, a language server that `act` shuts down (`shutdownServer`). A
server `act` leaves running is killed and reaped, so its file workers see their stdin close and
exit. That is expected after `act` failed; after it returned, it is a cleanup failure. -/
def withServer (child : IO.Process.Child Ipc.ipcStdioConfig) (act : Ipc.IpcM α) : IO α := do
  let outcome ← (ReaderT.run act child).toBaseIO
  -- An error here means `act` already reaped the server.
  unless (← child.tryWait.toBaseIO) matches .ok none do
    return ← IO.ofExcept outcome
  let mut issues := #[]
  if outcome matches .ok _ then
    issues := issues.push "the case returned without shutting the server down; it was killed"
  if let .error error ← (do child.kill; discard child.wait).toBaseIO then
    issues := issues.push s!"killing the server failed: {error}"
  BeamTest.Fixture.finishWithIssues outcome issues

/-- Run `act` against one `lean --server` with the Beam plugin. The server's module search path is
the checkout's build output, stated here instead of inherited from `lake env`, so documents may
import the test library's built modules. So is `lake env`'s shared-library path: the plugin links
the SDK's Lake library, and `lean`'s own runpath does not cover a library it loads. The server also runs from that directory, which is outside
any Lake workspace: each file worker's `lake setup-file` then finds no lakefile and exits at once,
and never builds into the checkout. These cases test the plugin; the broker's worker cases own the
Lake path. -/
def withLeanServer (act : Ipc.IpcM α) : IO α := do
  let plugin ← BeamTest.Fixture.pluginPath
  let lean ← BeamTest.Fixture.Program.sdk "lean"
  let searchPath := (← BeamTest.Fixture.repoRoot) / ".lake" / "build" / "lib" / "lean"
  let some sdk := lean.path.parent.bind (·.parent)
    | throw <| IO.userError s!"cannot locate the SDK of {lean.path}"
  let sdkLibraries := if System.Platform.isWindows then sdk / "bin" else sdk / "lib" / "lean"
  let libraryPath := match ← IO.getEnv Lake.sharedLibPathEnvVar with
    | some inherited => s!"{sdkLibraries}{System.SearchPath.separator}{inherited}"
    | none => sdkLibraries.toString
  let child ← BeamTest.Fixture.spawn lean
    #["--server", s!"--plugin={plugin}", "-DstderrAsMessages=false", "-Dexperimental.module=true"]
    (stdio := Ipc.ipcStdioConfig) (cwd := searchPath)
    (env := #[("LEAN_PATH", some searchPath.toString), (Lake.sharedLibPathEnvVar, some libraryPath)])
  withServer child act

def initializeServer : Ipc.IpcM Unit := do
  let initializationOptions? : Option InitializationOptions := some {
    hasWidgets? := some true
    logCfg? := none
  }
  let capabilities : ClientCapabilities := {
    textDocument? := some {
      completion? := some {
        completionItem? := some {
          insertReplaceSupport? := true
        }
      }
    }
  }
  Ipc.writeRequest ⟨0, "initialize", { initializationOptions?, capabilities : InitializeParams }⟩
  let _ ← Ipc.readResponseAs 0 InitializeResult
  Ipc.writeNotification ⟨"initialized", InitializedParams.mk⟩

/-- Shut the server down and reap it. An ordinary shutdown ends with exit status 0. -/
def shutdownServer (requestNo : Nat) : Ipc.IpcM Unit := do
  Ipc.shutdown requestNo
  let status ← Ipc.waitForExit
  unless status == 0 do
    throw <| IO.userError s!"the server exited {status} after an ordinary shutdown"

end BeamTest.TestHarness
