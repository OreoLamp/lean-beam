/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Broker.LakeHelper
import BeamTest.Assert
import BeamTest.Fixture
import Beam.Task

open Lean Beam.Broker BeamTest.Assert

namespace BeamTest.Broker.HelperOutcomeTest

private def requireIOError (label : String) (result : Except IO.Error α)
    (message : String) : IO Unit := do
  match result with
  | .error (.userError actual) => require label (actual == message)
  | _ => throw <| IO.userError s!"{label}: missing original IO error"

private def failureOf (result : Except BrokerFailure α) : IO BrokerFailure :=
  match result with
  | .error failure => pure failure
  | .ok _ => throw <| IO.userError "expected helper failure"

private def checkResponseCodec : IO Unit := do
  let result : LeanServerLakeEnv := { env := #[("X", some "value")], moreServerArgs := #["--flag"] }
  let success := LakeHelperResponse.encode (.ok result : Except BrokerFailure LeanServerLakeEnv)
  require "helper success keeps its wire shape"
    (success.compress == (toJson <| Response.success (toJson result)).compress)
  match ← IO.ofExcept <| LakeHelperResponse.decode (α := LeanServerLakeEnv) success with
  | .ok actual => require "typed environment round trip" ((toJson actual).compress == (toJson result).compress)
  | .error _ => throw <| IO.userError "valid helper result rejected"
  for code in BrokerFailureCode.all do
    for message in ["", "helper failure"] do
      for data? in [none, some Json.null, some <| Json.mkObj [("detail", toJson "preserved")]] do
        let failure : BrokerFailure := { code, message, data? }
        let wire := LakeHelperResponse.encode (.error failure : Except BrokerFailure LeanServerLakeEnv)
        require s!"{code.name} keeps its wire shape"
          (wire.compress == (toJson failure.toResponse).compress)
        let actual ← failureOf (← IO.ofExcept <| LakeHelperResponse.decode (α := LeanServerLakeEnv) wire)
        require "typed failure preserves code" (actual.code == code)
        require "typed failure preserves message" (actual.message == message)
        require "typed failure preserves optional data"
          ((actual.data?.map Json.compress) == (data?.map Json.compress))
  let minimal := Json.mkObj [("ok", toJson false), ("error", Json.mkObj [("code", toJson "invalidParams")])]
  let defaultFailure ← failureOf (← IO.ofExcept <| LakeHelperResponse.decode (α := Json) minimal)
  require "missing message keeps empty default" (defaultFailure.message.isEmpty && defaultFailure.data?.isNone)
  let failure := LakeHelperResponse.encode
    (.error { code := .invalidParams } : Except BrokerFailure Json)
  let result := LakeHelperResponse.encode (.ok Json.null : Except BrokerFailure Json)
  match ← IO.ofExcept <| LakeHelperResponse.decode (α := Json) result with
  | .ok .null => pure ()
  | _ => throw <| IO.userError "explicit null result must be accepted as a present Json payload"
  for wire in #[Json.null, Json.mkObj [], Json.mkObj [("ok", toJson true)],
      Json.mkObj [("ok", toJson false)], result.setObjVal! "error" Json.null,
      failure.setObjVal! "result" Json.null, result.setObjVal! "extra" Json.null,
      result.setObjVal! "ok" (toJson "true"),
      Json.mkObj [("ok", toJson false), ("error", Json.mkObj [("code", toJson "unknown")])],
      Json.mkObj [("ok", toJson false), ("error", Json.mkObj [
        ("code", toJson "invalidParams"), ("extra", Json.null)])]] do
    require s!"invalid helper envelope rejected: {wire.compress}"
      (!(LakeHelperResponse.decode (α := Json) wire).isOk)

private def checkHelperOutcomes : IO Unit := do
  let data := Json.mkObj [("marker", toJson "original data")]
  let success := Json.mkObj [("value", toJson 7)]
  let remote : BrokerFailure := {
    code := .invalidParams, message := "original helper error", data? := some data }
  let cancelled : BrokerFailure := {
    code := .requestCancelled, message := "original cancellation", data? := some data }
  let outcomes : Array (Except BrokerFailure Json × Option Json) := #[
    (.ok success, some <| LakeHelperResponse.encode (.ok success : Except BrokerFailure Json)),
    (.error cancelled, none),
    -- A reply observed before cancellation is evidence, not a successful typed outcome.
    (.error cancelled, some <| LakeHelperResponse.encode (.ok success : Except BrokerFailure Json)),
    (.error { code := .workerExited, message := "original worker exit", data? := some data }, none),
    (.error { code := .internalError, message := "original timeout", data? := some data }, none),
    (.error remote, some <| LakeHelperResponse.encode (.error remote : Except BrokerFailure Json))
  ]
  for (outcome, observedResponse?) in outcomes do
    for jobFails in [false, true] do
      for directoryFails in [false, true] do
        for outputFails in [false, true] do
          let removals ← IO.mkRef (0 : Nat)
          let job : Beam.ProcessJob.Completion (Except BrokerFailure Json) := {
            operation := .ok outcome
            cleanup := if jobFails then .error (IO.userError "job cleanup") else .ok ()
          }
          let completed ← LakeHelperJob.Internal.complete (pure job) do
            removals.modify (· + 1)
            if directoryFails then throw <| IO.userError "directory cleanup"
          let outputCleanup : Except IO.Error Unit :=
            if outputFails then .error (IO.userError "output cleanup") else .ok ()
          let completed := { completed with outputCleanup, observedResponse? }
          require "directory removal runs once" ((← removals.get) == 1)
          let projected : Except BrokerFailure Json :=
            LakeHelperJob.Internal.projectCompletion .prepareSave completed
          let clean : LakeHelperJob.Completion Json := {
            completed with jobCleanup := .ok (), directoryCleanup := .ok (), outputCleanup := .ok () }
          let original : Except BrokerFailure Json :=
            LakeHelperJob.Internal.projectCompletion .prepareSave clean
          match outcome, original with
          | .ok expected, .ok actual =>
              require "helper success retained unchanged" (actual.compress == expected.compress)
          | .error expected, .error actual =>
              require "typed failure unchanged"
                ((toJson actual.toResponse).compress == (toJson expected.toResponse).compress)
          | _, _ => throw <| IO.userError "clean helper projection changed the operation category"
          if jobFails || directoryFails || outputFails then
            let failure ← failureOf projected
            require "cleanup failure is not cancellation-only or unqualified success"
              (failure.code == .internalError)
            let info := failure.data?.getD Json.null
            requireJsonString "cleanup reason" "reason" "helperCleanupFailed" info
            let cleanup ← requireObjVal "cleanup context" "cleanup" info
            if jobFails then requireJsonString "job cleanup" "processJob" "job cleanup" cleanup
            else requireFieldAbsent "job cleanup" "processJob" cleanup
            if directoryFails then
              requireJsonString "directory cleanup" "temporaryDirectory" "directory cleanup" cleanup
            else requireFieldAbsent "directory cleanup" "temporaryDirectory" cleanup
            if outputFails then requireJsonString "output cleanup" "outputCapture" "output cleanup" cleanup
            else requireFieldAbsent "output cleanup" "outputCapture" cleanup
            let operation ← requireObjVal "operation outcome" "operationOutcome" info
            match original with
            | .ok _ => requireJsonString "successful operation" "status" "succeeded" operation
            | .error expected =>
              requireJsonString "failed operation" "status" "failed" operation
              let error ← requireObjVal "original error" "error" operation
              requireJsonString "original code" "code" expected.code.name error
              requireJsonString "original message" "message" expected.message error
              let retainedData ← requireObjVal "original data" "data" error
              requireJsonString "retained data" "marker" "original data" retainedData
            if let some response := observedResponse? then
              let retained ← requireObjVal "operation receipt" "operationResponse" info
              require "raw response retained" (retained.compress == response.compress)
            else requireFieldAbsent "unobserved reply is not fabricated" "operationResponse" info
          else
            match original, projected with
            | .ok expected, .ok actual => require "clean success unchanged" (actual.compress == expected.compress)
            | .error expected, .error actual =>
              require "clean typed failure unchanged"
                ((toJson actual.toResponse).compress == (toJson expected.toResponse).compress)
            | _, _ => throw <| IO.userError "clean operation changed category"
  let completed ← LakeHelperJob.Internal.complete
    (α := Json) (throw <| IO.userError "setup IO failure") (throw <| IO.userError "directory cleanup")
  requireIOError "setup IO failure retained" completed.operation "setup IO failure"
  requireIOError "outer cleanup does not erase setup failure" completed.directoryCleanup "directory cleanup"
  let projected : Except BrokerFailure Json := LakeHelperJob.Internal.projectCompletion .serverEnv completed
  let failure ← failureOf projected
  require "setup and cleanup fail overall" (failure.code == .internalError)

private def checkInvalidResponse : IO Unit := do
  let data := Json.mkObj [("marker", toJson "unknown error data")]
  for response in #[toJson <| Response.success (Json.str "invalid environment"),
      toJson <| Response.errorResult { error := { code := "unknownFixtureError", message := "remote", data? := some data } },
      Json.mkObj [("ok", toJson true), ("result", Json.null), ("error", Json.null)]] do
    let decoded := LakeHelperResponse.decode (α := LeanServerLakeEnv) response
    require "invalid wire rejected before cleanup" (!decoded.isOk)
    let completion : LakeHelperJob.Completion LeanServerLakeEnv := {
      operation := decoded.mapError IO.userError
      observedResponse? := some response
      jobCleanup := .error (IO.userError "cleanup")
      directoryCleanup := .ok ()
    }
    let result : Except BrokerFailure LeanServerLakeEnv :=
      LakeHelperJob.Internal.projectCompletion .serverEnv completion
    let failure ← failureOf result
    let info := failure.data?.getD Json.null
    let receipt ← requireObjVal "invalid operation receipt" "operationResponse" info
    require "invalid/unknown response survives failed cleanup" (receipt.compress == response.compress)
    let operation ← requireObjVal "invalid operation outcome" "operationOutcome" info
    requireJsonString "invalid operation still fails" "status" "failed" operation
    let error ← requireObjVal "decoding error" "error" operation
    requireJsonString "decoding error code" "code" "internalError" error

private def checkEarlyOutputRetirement : IO Unit :=
  BeamTest.Fixture.withScratchDir fun temporary => do
    for cancelled in [false, true] do
      let output ← Beam.WorkspaceOutput.Buffer.create
      let some publisher ← output.borrow | throw <| IO.userError "fixture could not borrow publisher"
      let cancelRef ← IO.mkRef cancelled
      let result : Except BrokerFailure Json ← LakeHelperJob.runRequest
        (temporary / "missing-helper") #[] .serverEnv Json.null {
          cancelRef? := some cancelRef, output? := some publisher }
      let failure ← failureOf result
      -- Depending on spawn semantics, a missing executable either fails setup or exits
      -- as an admitted child. Both paths must retire its output capability.
      let expected := if cancelled then failure.code == .requestCancelled
        else failure.code == .internalError || failure.code == .workerExited
      require s!"early helper failure retains its category (cancelled={cancelled}): {(toJson failure.toResponse).compress}"
        expected
      let activity ← output.activity
      publisher.offer .stdout "late output from retired helper"
      require "cancellation/launch failure retires the borrowed publisher" ((← output.activity) == activity)

@[beam_cases inprocess]
def cases : Array (Case (IO Unit)) := #[
  ⟨"broker.lake-helper.response-codec", checkResponseCodec⟩,
  ⟨"broker.lake-helper.completion-projection", checkHelperOutcomes⟩,
  ⟨"broker.lake-helper.invalid-response", checkInvalidResponse⟩,
  ⟨"broker.lake-helper.early-output-retirement", checkEarlyOutputRetirement⟩
]

end BeamTest.Broker.HelperOutcomeTest
