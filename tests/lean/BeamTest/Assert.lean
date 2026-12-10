/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Broker.Protocol
import Lean

open Lean

namespace BeamTest.Assert

namespace Pure

def require (label : String) (cond : Bool) : Except String Unit := do
  unless cond do
    throw label

/-- Require `actual == expected`, showing both on failure. -/
def requireEq [BEq α] [Repr α] (label : String) (actual expected : α) : Except String Unit := do
  unless actual == expected do
    throw s!"{label}: expected {reprStr expected}, got {reprStr actual}"

def requireSome (label : String) : Option α → Except String α
  | some value => pure value
  | none => throw s!"{label}: expected a value, got none"

/-- Require a failed result and return its error. -/
def requireErr (label : String) : Except ε α → Except String ε
  | .error error => pure error
  | .ok _ => throw s!"{label}: expected an error, got a success"

def requireObjVal (label field : String) (json : Json) : Except String Json := do
  match json.getObjVal? field with
  | .ok value => pure value
  | .error err => throw s!"{label}: missing field {field}: {err}\n{json.compress}"

def requireFieldPresent (label field : String) (json : Json) : Except String Unit := do
  discard <| requireObjVal label field json

def requireFieldAbsent (label field : String) (json : Json) : Except String Unit := do
  match json.getObjVal? field with
  | .ok _ => throw s!"{label}: unexpected field {field}: {json.compress}"
  | .error _ => pure ()

def requireJsonString (label field expected : String) (json : Json) : Except String Unit := do
  match json.getObjValAs? String field with
  | .ok actual =>
      if actual != expected then
        throw s!"{label}: expected {field}={expected}, got {json.compress}"
  | .error err =>
      throw s!"{label}: invalid string field {field}: {err}\n{json.compress}"

def requireJsonInt (label field : String) (expected : Int) (json : Json) : Except String Unit := do
  match json.getObjValAs? Int field with
  | .ok actual =>
      if actual != expected then
        throw s!"{label}: expected {field}={expected}, got {json.compress}"
  | .error err =>
      throw s!"{label}: invalid int field {field}: {err}\n{json.compress}"

def requireJsonBool (label field : String) (expected : Bool) (json : Json) : Except String Unit := do
  match json.getObjValAs? Bool field with
  | .ok actual =>
      if actual != expected then
        throw s!"{label}: expected {field}={expected}, got {json.compress}"
  | .error err =>
      throw s!"{label}: invalid bool field {field}: {err}\n{json.compress}"

def requireJsonNull (label field : String) (json : Json) : Except String Unit := do
  match ← requireObjVal label field json with
  | Json.null => pure ()
  | value => throw s!"{label}: expected {field}=null, got {value.compress}"

def expectOk (label : String) (result : Except ε α) [ToString ε] : Except String α := do
  match result with
  | .ok value => pure value
  | .error err => throw s!"{label}: {err}"

/-- Compare JSON as emitted on the wire. Lean's internal number representation can distinguish
two values that serialize to the same numeral, such as a whole millisecond represented in tenths. -/
def requireJsonEq (label : String) (actual expected : Json) : Except String Unit :=
  let actualWire := actual.compress
  let expectedWire := expected.compress
  require s!"{label}: expected {expectedWire}\ngot {actualWire}" (actualWire == expectedWire)

open Beam.Broker (Error Response) in
def requireErrorCode (label expectedCode : String) (response : Response) : Except String Error := do
  match response with
  | .successResult .. =>
      throw s!"{label}: expected error response, got {(toJson response).compress}"
  | .errorResult failure =>
      if failure.error.code != expectedCode then
        throw s!"{label}: expected code={expectedCode}, got {(toJson response).compress}"
      pure failure.error

def requireError (label expectedCode expectedMessage : String)
    (response : Beam.Broker.Response) : Except String Beam.Broker.Error := do
  let error ← requireErrorCode label expectedCode response
  if error.message != expectedMessage then
    throw s!"{label}: expected message={expectedMessage}, got {(toJson response).compress}"
  pure error

def requireResponseResult (label : String) (resp : Beam.Broker.Response) : Except String Json := do
  match resp with
  | .successResult result .. => pure result
  | .errorResult .. => throw s!"{label}: expected result payload, got {(toJson resp).compress}"

def requireErrorData (label : String) (err : Beam.Broker.Error) : Except String Json := do
  match err.data? with
  | some data => pure data
  | none => throw s!"{label}: expected error data, got {(toJson err).compress}"

end Pure

def require (label : String) (cond : Bool) : IO Unit :=
  IO.ofExcept (Pure.require label cond)

/-- Return the failure message of an action that must fail. -/
def failureMessage (label : String) (action : IO α) : IO String := do
  match ← action.toBaseIO with
  | .ok _ => throw <| IO.userError s!"{label}: unexpectedly succeeded"
  | .error error => pure error.toString

/-- Require that `action` fails for the expected reason, not merely that it fails. The reason
must be non-empty: every message contains the empty string. -/
def requireFailure (label needle : String) (action : IO α) : IO Unit := do
  if needle.isEmpty then
    throw <| IO.userError s!"{label}: requireFailure needs a non-empty expected reason"
  let message ← failureMessage label action
  unless message.contains needle do
    throw <| IO.userError s!"{label}: expected a failure containing {needle.quote}, got {message.quote}"

def requireEq [BEq α] [Repr α] (label : String) (actual expected : α) : IO Unit :=
  IO.ofExcept (Pure.requireEq label actual expected)

def requireSome (label : String) (value? : Option α) : IO α :=
  IO.ofExcept (Pure.requireSome label value?)

def requireErr (label : String) (result : Except ε α) : IO ε :=
  IO.ofExcept (Pure.requireErr label result)

def requireObjVal (label field : String) (json : Json) : IO Json :=
  IO.ofExcept (Pure.requireObjVal label field json)

def requireFieldPresent (label field : String) (json : Json) : IO Unit :=
  IO.ofExcept (Pure.requireFieldPresent label field json)

def requireFieldAbsent (label field : String) (json : Json) : IO Unit :=
  IO.ofExcept (Pure.requireFieldAbsent label field json)

def requireJsonString (label field expected : String) (json : Json) : IO Unit :=
  IO.ofExcept (Pure.requireJsonString label field expected json)

def requireJsonInt (label field : String) (expected : Int) (json : Json) : IO Unit :=
  IO.ofExcept (Pure.requireJsonInt label field expected json)

def requireJsonBool (label field : String) (expected : Bool) (json : Json) : IO Unit :=
  IO.ofExcept (Pure.requireJsonBool label field expected json)

def requireJsonNull (label field : String) (json : Json) : IO Unit :=
  IO.ofExcept (Pure.requireJsonNull label field json)

def expectOk (label : String) (result : Except ε α) [ToString ε] : IO α :=
  IO.ofExcept (Pure.expectOk label result)

def requireErrorCode (label code : String) (response : Beam.Broker.Response) : IO Beam.Broker.Error :=
  IO.ofExcept (Pure.requireErrorCode label code response)

def requireError (label code message : String) (response : Beam.Broker.Response) :
    IO Beam.Broker.Error :=
  IO.ofExcept (Pure.requireError label code message response)

def requireResponseResult (label : String) (response : Beam.Broker.Response) : IO Json :=
  IO.ofExcept (Pure.requireResponseResult label response)

def requireErrorData (label : String) (error : Beam.Broker.Error) : IO Json :=
  IO.ofExcept (Pure.requireErrorData label error)

end BeamTest.Assert
