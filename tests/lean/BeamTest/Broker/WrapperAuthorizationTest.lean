/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Broker.Server
import BeamTest.Broker.FixtureUtil
import BeamTest.Broker.JsonAssert

/-! Own the wrapper daemon capability check and its workspace-operation restrictions. -/
namespace BeamTest.Broker.WrapperAuthorizationTest

open Beam.Broker
open BeamTest.Broker.JsonAssert
open BeamTest.Broker.TestUtil (withScratchDir)

def run : IO Unit := withScratchDir fun base => do
  let rootPath := base / "workspace"
  IO.FS.createDirAll rootPath
  let root ← Beam.resolveExistingPath rootPath
  let capability := "generation-secret"
  let runtime ← Beam.Broker.ServerRuntime.create
    ({ root } : Beam.Broker.BrokerConfig) "fixture"
    (.wrapper { daemonId := "generation-a", configHash := "config-a" } capability)
  try
    for (label, capability?) in [
        ("missing", none),
        ("wrong", some "another-generation-secret")
      ] do
      let response ← runtime.dispatchRequest { Request.stats with
        daemonCapability? := capability?
      }
      require s!"wrapper daemon should reject {label} capability"
        (response.error?.any fun err =>
          err.code == "invalidParams" && err.message.contains "invalid Beam daemon capability")

    let stats ← runtime.dispatchRequest { Request.stats with
      daemonCapability? := some capability
    }
    require "wrapper daemon should admit the exact generation capability" stats.ok

    for payload in #[RequestPayload.initWorkspace { root := root.toString }, .listWorkspaces, .dropWorkspace] do
      let response ← runtime.dispatchRequest {
        payload
        workspaceId? := some "fixture"
        daemonCapability? := some capability
      }
      require s!"wrapper daemon should disable dynamic {payload.op.key}"
        (response.error?.any fun err =>
          err.code == "invalidParams" && err.message.contains "wrapper-owned daemon mode")
  finally runtime.close

end BeamTest.Broker.WrapperAuthorizationTest
