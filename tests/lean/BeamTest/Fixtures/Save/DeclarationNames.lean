/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

namespace Outer

theorem inNamespace : (1 : Nat) = 2 := rfl

mutual
  def evenish : Nat → Bool
    | 0 => true
    | n + 1 => oddish n
  def oddish : Nat → Bool
    | 0 => false
    | n + 1 => (evenish n : Nat)
end

example : (2 : Nat) = 3 := rfl

theorem _root_.rootLevel : (1 : Nat) = 3 := rfl

end Outer

set_option maxRecDepth 1000 in
theorem viaIn : (2 : Nat) = 4 := rfl

theorem clean : True := trivial
