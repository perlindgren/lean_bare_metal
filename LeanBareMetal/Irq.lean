/-
  Second device demo: the NVIC interrupt controller, driven from Lean,
  with the `World` token STOLEN across the exception boundary -- and
  world-passing hidden behind `do` notation (LeanBareMetal/Eff).

  Choreography (C side: `device/lean_irq.c` + the vector slot in
  `src/startup.c`):
    1. main prints `init`, swaps the world into a C-owned cell (main now
       runs on the filler it gets back), configures IRQ13, and pends it
       twice in software through NVIC ISPR0.
    2. Each pend makes the HARDWARE take the exception: the core vectors
       IRQ13 into the C trampoline `lean_irq13_isr`. The TRAMPOLINE does
       the world handshake -- it steals the live token from the cell
       (filler in) and calls the Lean handler AS A FUNCTION ON THE TOKEN;
       the handler prints `irq` and simply RETURNS, the exception frame
       unwinds, and the trampoline puts the handler's final token back
       into the cell for main.
    3. main resumes where the pend interrupted it, its next `swapWorld`
       takes the world back out of the cell (the very token the ISR
       threaded through its prints), says `returned`, and exits/parks.

  Why the cell, why the trampoline: an exception boundary cannot carry
  arguments, so the token lives in a C global and whoever crosses swaps it.
  The handshake is the BOUNDARY's job -- the C trampoline, handler mode,
  two instructions of swap -- and the Lean handler is then the pure
  shape the boundary cannot express but C can call: `World → World`, the
  unboxed ABI `uint8_t (uint8_t)` itself. It runs in FULL on every
  interrupt (its body mentions its argument, so codegen has no closed
  term to freeze); it preserves no state.

  How `do` hides the threading (`LeanBareMetal/Eff.lean`): `Eff α` IS
  `World → World`. `;` in a do block composes endomorphisms, so a
  statement like `semiPutc 105` never mentions the token -- the wire is
  the monad's carrier. The generated C is the same inline extern chain
  the hand-rolled `let w := ...` ladder used to be: no pairs, no
  closures, no allocation (verify -- see codegen notes below).

  Codegen notes (verified against generated C):
    * `lean_irq_entry  : uint8_t (uint8_t)` -- `(entryAct...).run ⟨x⟩`;
      x seeds the token (C main passes 1; `lean_semi_world`'s one-argument
      workaround for nullary externs is no longer needed here -- the run
      seed IS the argument).
    * `lean_irq_handler: uint8_t (uint8_t)` -- exported at type `Eff Unit`
      (whnf `World → World`). Referencing the token defeats the closed-term
      freeze that memoized the old no-argument handler in a
      `lean_uint8_once` cell (see git history f6f0f44 for the `Unit` +
      `unsafeCast` workaround this replaced).
    * The `unsafe` markers are the `Eff` bind's junk-`α` tax (Eff.lean),
      never runtime reinterpretation: every action is `Eff Unit`, every
      binder `fun _ => ...`.
    * Device rule -- no allocation in the ISR -- holds for `println` too:
      a small `String` literal compiles to a `static const
      lean_string_object` in flash with `.m_rc = 0` (the runtime's
      "permanent" marker), and `lean_semi_puts` walks that object in place
      (a C for-loop, no copy, nothing allocated). Verify in generated C:
      no `lean_alloc*`, no `lean_mk_string`, no `lean_inc` in the handler
      body. A flexible formatting macro (numbers, padding) is a later
      rung; for now the demos print static strings only.
-/
import LeanBareMetal.Device
import LeanBareMetal.Eff

namespace LeanBareMetal.Irq

open LeanBareMetal.Device
open LeanBareMetal.Eff

/-- NVIC bridge (C: `device/lean_irq.c`): set IRQ priority + unmask it in
    `NVIC_ISER0`; software-pend via `NVIC ISPR0`. The pending bit is ALL
    they touch -- the hardware then decides when the handler runs. -/
@[extern "lean_irq_enable"]
opaque nvicEnable : UInt8 → World → World

@[extern "lean_irq_pend"]
opaque nvicPend : UInt8 → World → World

/-- The world cell (C: `device/lean_irq.c`): exchange the caller's token
    with the cell's. Whoever calls it owns what comes out and no longer
    owns what went in. Its type `World → World` makes it a bona fide do
    statement: `swapWorld` in a block means "stash my live token, continue
    with whatever the cell held". -/
@[extern "lean_world_swap"]
opaque swapWorld : World → World

-- Monadic views on the byte bridges: eta-expansion only, zero cost.
-- (`putc`, `putStr`, `println` come from LeanBareMetal/Eff.)
def enableIrq (irq : UInt8) : Eff Unit :=
  liftW (nvicEnable irq)

def pend (irq : UInt8) : Eff Unit :=
  liftW (nvicPend irq)

def exitWith (code : UInt8) : Eff Unit :=
  liftW (semiExit code)

/-- The interrupt handler, attached to the vector via the C trampoline.
    The trampoline stole the world and passes it in; the print threads
    it; the token the handler ends on is what the trampoline gives back to
    the cell. No arguments to set up, no state to restore -- it is an
    endomorphism, and C is calling it AS one, so every interrupt runs the
    print again. The string literal allocates NOTHING per call: it is a
    flash-static `lean_string_object` that `lean_semi_puts` walks in place. -/
@[export lean_irq_handler]
unsafe def irqHandler : Eff Unit :=
  println "irq"

/-- The choreography as an effect. Reads like the story: print `init`,
    `swapWorld` (the world is GONE from the chain -- main continues on the
    filler the cell returns), arm, pend twice (each pend is preempted by
    the hardware taking IRQ13: the trampoline steals, the handler prints
    `irq`, the world lands back in the cell), `swapWorld` again (resume
    WITH the ISR's world), print `returned`, park (default build) / exit 0
    (test build). -/
unsafe def entryAct : Eff Unit := do
  println "init"
  swapWorld -- lose the world to the cell; continue on its filler
  enableIrq 13
  pend 13 -- NVIC steps run ON THE FILLER: ordered effects,
  pend 13 -- no ownership required
  swapWorld -- resume WITH THE ISR'S WORLD
  println "returned"
  exitWith 0

/-- The C entry point (`uint8_t lean_irq_entry(uint8_t)`): run `entryAct`
    on the seeded token (C main passes 1; the `lean_semi_world` one-arg
    workaround for nullary externs is gone -- the run seed IS the
    argument) and hand C the final token of the thread. -/
@[export lean_irq_entry]
unsafe def entry (x : UInt8) : World :=
  entryAct.run ⟨x⟩

end LeanBareMetal.Irq
