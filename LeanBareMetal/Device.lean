/-
  Device-executable subset: this module alone gets cross-compiled (via the
  Lean-generated C) for the lm3s6965evb Cortex-M3 and runs on bare metal.

  Constraints for the generated C to remain portable to a small static
  link closure:
    * no List / Array / String / IO / deriving -- they drag in compiled
      `Init` code (`l_*` symbols), which we cannot produce for ARM here
    * only machine-sized Nat/UInt8 arithmetic so the bignum fallbacks
      (`lean_nat_big_*`) stay dead code we merely need to link against

### Effects

Lean 4 has no way to mark an `opaque extern` as side-effectful, and the
compiler dead-code-eliminates calls to pure functions whose results go
unused (verified: digit puts were erased from the firmware). `IO`/`BaseIO`
would carry the token correctly but drag in the whole IO runtime.

So we use world-passing style, exactly the `RealWorld` trick the standard
library uses, miniaturized: an abstract `World` type flows through every
effectful call. `semiPutc c w` consumes `w` and produces the next one, so
each call is data-dependent on the previous -- nothing can be erased or
reordered, and the program text says so openly.
-/
namespace LeanBareMetal.Device

/-! Abstract state token: one phantom byte, owned by the C runtime.
    (Single-field structure => the extern convention passes it unboxed,
    so world-threading costs zero allocations -- just a register.) -/

structure World : Type where
  stamp : UInt8
  deriving Inhabited

/-- Create the initial world token (C: `uint8_t lean_semi_world(uint8_t)`;
    the argument is a placeholder -- nullary externs hit a codegen snag,
    so world creation goes through a one-argument function). -/
@[extern "lean_semi_world"]
opaque initWorld : UInt8 → World

/-- Semihosting bridges (see `device/lean_shims.c`): UInt8 and World both
    cross unboxed as `uint8_t`. -/
@[extern "lean_semi_putc"]
opaque semiPutc : UInt8 → World → World

@[extern "lean_semi_exit"]
opaque semiExit : UInt8 → World → World

/-- String bridge: `String` crosses boxed (a `lean_object*` at the lean
    string object) and C walks its bytes in place -- no ByteArray copy, so
    no allocation even in an ISR (see `putStr` in Eff.lean for the why). -/
@[extern "lean_semi_puts"]
opaque semiPuts : String → World → World

/-- Allocator conformance bridge (see `device/lean_shims.c`): snapshot the
    recycling allocator's counters, then assert the demo's blocks came back. -/
@[extern "lean_rt_mark_baseline"]
opaque markBaseline : World → World

@[extern "lean_rt_assert_recycled"]
opaque assertRecycled : World → World

/-- 6 * 7 by repeated addition: tail recursive, all values scalar Nat. -/
def addLoop : Nat → Nat → Nat
  | 0, acc => acc
  | n + 1, acc => addLoop n (acc + 7)

def answer : Nat :=
  addLoop 6 0

/-- Print `a` in decimal (two digits) via semihosting, then the newline. -/
def putNat (a : Nat) : World → World := fun w =>
  let w := semiPutc (UInt8.ofNat (48 + a / 10)) w
  let w := semiPutc (UInt8.ofNat (48 + a % 10)) w
  semiPutc 10 w

/-! ### Recycling-allocator demo

A linked list of UInt32 values: `create n` builds `cons 1 (cons 2 ... nil)`
(10 nodes, each a 16-byte ctor -- exactly class 1 of the proven spec),
`sumLoop` folds it, and dropping the list's last reference releases every
cons back to the LIFO free list. The spec (`LeanBareMetal.Rt.Alloc`) proves
this is the behavior; `assertRecycled` checks on the device that the C
actually exhibits it. -/

inductive U32List where
  | nil : U32List
  | cons (v : UInt32) (h : U32List) : U32List

/-- `createLoop fuel v acc` = cons `v` .. `v + fuel - 1` onto `acc`. -/
def createLoop : Nat → UInt32 → U32List → U32List
  | 0, _, acc => acc
  | n + 1, v, acc => createLoop n (v + 1) (U32List.cons v acc)

def create (n : Nat) : U32List :=
  createLoop n 1 U32List.nil

/-- Fold the list (tail recursive; forces the runtime to touch, then drop,
    every node). -/
def sumLoop : U32List → UInt32 → UInt32
  | U32List.nil, acc => acc
  | U32List.cons v h, acc => sumLoop h (acc + v)

/-- Print a UInt32 < 1000 in decimal, then the newline. -/
def putU32 (a : UInt32) : World → World := fun w =>
  let w := semiPutc ((48 + a / 100).toUInt8) w
  let w := semiPutc ((48 + (a % 100) / 10).toUInt8) w
  let w := semiPutc ((48 + a % 10).toUInt8) w
  semiPutc 10 w

/-- Build the list INSIDE a function call and sum it immediately. Load-
    bearing: a closed `create 10` bound by a plain `let` is floated by the
    codegen into a memoized static (`lean_obj_once`) that the runtime holds
    forever -- verified on device: 10 allocs, 0 frees. Seeding the builder
    with `w.stamp` makes the list data-dependent on the (opaque, runtime)
    world token, so it cannot be floated: it is a genuine dynamic value
    whose last reference dies inside this call, exercising the release
    protocol. `initWorld` yields stamp 0, so the printed sum is 1+..+10. -/
def callCreate : Nat → World → (UInt32 × World) := fun n w =>
  let v := 1 + UInt8.toUInt32 w.stamp
  let l := createLoop n v U32List.nil
  let s := sumLoop l 0
  (s, w)

/-- The C entry point: `uint8_t device_entry(uint8_t)` (UInt8 and World
    both unboxed). Effectively never returns: `semiExit` parks (or, in
    test builds, terminates QEMU) inside the C shim.

    Ordering is the test: baseline snapshot -> 10 cons allocated and folded
    (every node dropped inside `callCreate`) -> assertion on the allocator's
    counters -> exit. -/
@[export device_entry]
def entry (x : UInt8) : World :=
  let w0 :=
    initWorld
      x -- x opaque: nothing downstream is a closed term, so no `lean_obj_once` memoization pins the pair + boxed sum forever
  let w1 := markBaseline w0
  let w2 := putNat answer w1 -- "42"
  let (s, w3) := callCreate 10 w2 -- "055", 10 allocs+frees
  let w3 := putU32 s w3 -- print the folded sum
  let w4 := assertRecycled w3
  semiExit 0 w4

end LeanBareMetal.Device
