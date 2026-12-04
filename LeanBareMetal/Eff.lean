/-
  `Eff` -- the device-effect monad that hides world-passing.

  `Eff α` IS the wire: an endomorphism of the world token (`World → World`
  -- the extern convention passes a single-field structure on `UInt8`
  unboxed, so the wire is a `uint8_t` in and out at the C boundary).
  It is deliberately NOT `StateM World` (whose actions return `α × World`):
  a pair allocation per statement is banned on this firmware, and in an
  ISR absolutely so. The monad offers exactly ONE power -- SEQUENCE: run
  one endomorphism, then the next, the token flowing through the wire and
  never appearing as a Lean-level value at the call sites.

  Consequences of a carrier that never produces an `α`:

  * `←` binds nothing meaningful. `bind` must hand its continuation *some*
    `α` and there is none to give, so it supplies an unspecified junk
    value -- the kernel tax, and the reason this file is `unsafe`.
    The law of the land: every action here is `Eff Unit` and every do
    desugaring is `fun _ => ...`, so the junk is never inspected. The
    monad's laws hold up to everything this carrier can observe: the
    world thread.

  * Codegen contract (re-verify after edits; see Irq.lean's header): a
    `do` block over `Eff` must lower to the same inline extern chain a
    hand-written `let w := ...` ladder produced -- no `lean_pair`, no
    closures, no allocation, and no `lean_*_once` cell for bodies that
    mention their argument.
-/
import LeanBareMetal.Device

namespace LeanBareMetal.Eff

open LeanBareMetal.Device

/-- A device effect: run something on the world, get the (threaded) world
    back. `_α` is phantom -- carried for the monad calculus, never
    inhabited (the underscore IS the statement). -/
def Eff (_α : Type) : Type :=
  World → World

/-- Lift any world-consuming computation (an `@[extern]` bridge) into the
    monad; this eta-expansion IS the world-passing, and do notation makes
    the call sites forget it. Note: a bridge that already has type
    `World → World` (`swapWorld`) is ALREADY an `Eff Unit` action --
    it needs no lift at all. -/
@[inline]
def liftW (f : World → World) : Eff Unit :=
  f

/-- Run an effect on a starting token: the one place the wire meets plain
    function land -- i.e. inside an `@[export]`ed C entry point, which
    hands the token in and receives the thread's last token back. -/
@[inline]
def Eff.run (act : Eff α) (w : World) : World :=
  act w

/-- The unspecified `α` `bind` hands its continuation. Never observed:
    every action is `Eff Unit`, every binder is `fun _ => ...`. -/
@[inline]
unsafe def junk (α : Type u) : α :=
  unsafeCast (α := Unit) (β := α) PUnit.unit

/-- `α` results do not exist on this wire; value maps are vacuous (the
    unused `_f` is not an oversight -- there is no value to map). -/
@[inline]
def Eff.map' (_f : α → β) (x : Eff α) : Eff β :=
  x

/-- The trivial effect: hand the token across untouched. -/
@[inline]
def Eff.pure' (_a : α) : Eff α := fun w => w

/-- Run `f`'s effect, then `x`'s, threading the token through both; the
    function the `Eff (α → β)` would have produced does not exist, and is
    not needed -- only the wire flows. (`x` is lazy because this toolchain's
    `Applicative.seq` is lazy; the `()` vanishes under inlining.) -/
@[inline]
def Eff.seq' (f : Eff (α → β)) (x : Unit → Eff α) : Eff β := fun w => (x ()) (f w)

/-- Sequencing proper: run `x`, then continue with the token. `k` receives
    the junk `α` (never inspected: every real binder is `fun _ => ...`). -/
@[inline]
unsafe def Eff.bind' (x : Eff α) (k : α → Eff β) : Eff β := fun w => k (junk _) (x w)

unsafe instance : Monad Eff where
  map := Eff.map'
  pure := Eff.pure'
  seq := Eff.seq'
  bind := Eff.bind'

-- ---------------------------------------------------------------- printing

/-- One byte to the semihosting console, world-threaded. -/
@[inline]
def putc (c : UInt8) : Eff Unit :=
  liftW (semiPutc c)

/-- Print a string constant: its raw UTF-8 bytes, no decoding (ASCII for
    the demos). A small literal compiles to a `static const
    lean_string_object` baked into flash with `.m_rc = 0` -- the runtime's
    marker for "permanent, never freed, no inc/dec needed" -- so calls
    (even from the ISR) allocate nothing and touch no allocator: the bridge
    just reads that in-place object. (Why a C bridge and not a Lean loop
    over `s.bytes`: the ByteArray projection compiles to
    `lean_string_to_utf8`, which COPIES the bytes into a fresh
    `lean_bytearray_object` -- an allocation per call, banned in the ISR,
    and a runtime symbol our minimal link doesn't even carry. The
    byte-level truth lives in C here, as it does for `putc`.) -/
unsafe def putStr (s : String) : Eff Unit :=
  liftW (semiPuts s)

/-- `println "irq"` -- the string's bytes, then `\n`. -/
unsafe def println (s : String) : Eff Unit := do
  putStr s
  putc 10

end LeanBareMetal.Eff
