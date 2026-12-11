/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.Server
import BeamTest.Fixture
import BeamTest.Assert
import BeamTest.Broker.ClientUtil

/-! Own the wrapper daemon capability check and its workspace-operation restrictions. -/
namespace BeamTest.Broker.WrapperAuthorizationTest

open Beam.Broker
open BeamTest.Assert
open BeamTest.Broker.ClientUtil (requireError)
open BeamTest.Fixture (withFixtureCleanup withScratchDir)

@[beam_case inprocess "broker.wrapper-authorization"]
def run : IO Unit := withScratchDir fun base => do
  let rootPath := base / "workspace"
  IO.FS.createDirAll rootPath
  let root ← Beam.resolveExistingPath rootPath
  let capability := "generation-secret"
  let runtime ← Beam.Broker.ServerRuntime.create
    ({ root } : Beam.Broker.BrokerConfig) "fixture"
    (.wrapper { daemonId := "generation-a", configHash := "config-a" } capability)
  withFixtureCleanup (cleanup := runtime.close) do
    -- The capability guards every operation before dispatch; `shutdown` is the one it protects.
    for request in [Request.stats, Request.shutdown] do
      for (label, capability?) in [
          ("missing", none),
          ("wrong", some "another-generation-secret")
        ] do
        let response ← runtime.dispatchRequest { request with
          daemonCapability? := capability?
        }
        discard <| requireError s!"wrapper daemon rejects {label} capability for {request.payload.op.key}"
          "invalidParams" "invalid Beam daemon capability" response

    let stats ← runtime.dispatchRequest { Request.stats with
      daemonCapability? := some capability
    }
    require "a refused shutdown leaves the runtime serving the exact generation capability" stats.ok

    for payload in #[RequestPayload.initWorkspace { root := root.toString }, .listWorkspaces, .dropWorkspace] do
      let response ← runtime.dispatchRequest {
        payload
        workspaceId? := some "fixture"
        daemonCapability? := some capability
      }
      discard <| requireError s!"wrapper daemon disables dynamic {payload.op.key}" "invalidParams"
        s!"broker op '{payload.op.key}' is unavailable in wrapper-owned daemon mode" response

end BeamTest.Broker.WrapperAuthorizationTest
