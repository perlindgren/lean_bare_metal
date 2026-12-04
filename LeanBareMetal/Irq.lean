/-
  Second device demo: the NVIC interrupt controller, driven from Lean,
  with the `World` token STOLEN across the exception boundary.

  Choreography (C side: `device/lean_irq.c` + the vector slot in
  `src/startup.c`):
    1. main prints `init`, swaps the world into a C-owned cell (main now
       holds only a filler token -- it has lost the world), configures
       IRQ13, and pends it in software through the NVIC `STIR` register.
    2. The core vectors IRQ13 through the table into the C trampoline
       `lean_irq13_isr`, which calls the Lean `irqHandler` -- no arguments,
       no return value in the C view. The handler STEALS the world out of
       the cell (swapping in a filler), prints `irq` through it, swaps it
       back, and RETURNS like any ordinary ISR (`bx lr` = exception return).
    3. main resumes exactly where the pend interrupted it, swaps the world
       back out of the cell (the ISR put it there -- the world survived the
       exception), and prints `returned`.

  Why the cell: the world token orders every effect, but an ISR has no
  arguments to receive it and no result to hand it back -- so the token
  lives in a C global (the "cell") and both contexts `swapWorld` it in and
  out. Swapping (not just reading) keeps the theft honest: whoever calls it
  owns what comes out and no longer owns what went in, and main resumes
  its effect chain only through the very world the ISR returned.

  Codegen notes (verified against generated C):
    * The handler's Lean type is `Unit -> UInt8`: a `Unit` RESULT would
      erase the effect chain (`()` carries no world), so the last
      expression is built from the final world token; the unboxed byte it
      returns is the C-visible "no return value" (the trampoline discards
      it). The `Unit` argument is codegen's formal `()` value, ignored.
    * The handler body is a closed term, so codegen memoizes it in a
      once-cell: it runs on the FIRST invocation. Fine for one pended
      interrupt; a handler doing per-irq work must thread real state
      through (see the Device demo's `w.stamp` lesson).
    * No `List` here (device rule): the strings are spelled out byte by
      byte, and the handler allocates nothing -- important since it runs
      in handler mode on top of whatever main was doing.
-/
import LeanBareMetal.Device

namespace LeanBareMetal.Irq
open LeanBareMetal.Device

/-- NVIC bridge (C: `device/lean_irq.c`): set IRQ priority + unmask it in
    `NVIC_ISER0`; and software-pend via `NVIC STIR` (the ARMv7M software
    trigger -- the interrupt fires as if the line were asserted). -/
@[extern "lean_irq_enable"] opaque nvicEnable : UInt8 → World → World
@[extern "lean_irq_pend"] opaque nvicPend : UInt8 → World → World

/-- The world cell (C: `device/lean_irq.c`): exchange the C-owned world
    token for the argument. Whoever calls it owns what comes out and no
    longer owns what went in. -/
@[extern "lean_world_swap"] opaque swapWorld : World → World

/-- The interrupt handler attached to the vector table via the C
    trampoline: no arguments, no return value in the C ABI. It steals the
    world from the cell, prints `irq`, returns the world, and RETURNS --
    the exception frame unwinds and main resumes. -/
@[export lean_irq_handler]
def irqHandler : Unit → UInt8 := fun _ =>
  let w := swapWorld default              -- steal: cell's world out, filler in
  let w := semiPutc 105 w                 -- 'i'
  let w := semiPutc 114 w                 -- 'r'
  let w := semiPutc 113 w                 -- 'q'
  let w := semiPutc 10 w                  -- '\n'
  let filler := swapWorld w               -- give the world back
  filler.stamp                            -- keeps the chain live; C ignores it

/-- The C entry point (`uint8_t lean_irq_entry(uint8_t)`):
    print `init` -> swap the world into the cell -> arm IRQ13 -> software
    pend. The pend preempts right there; the ISR prints `irq` and returns;
    main resumes, swaps the world back (it is the world the ISR returned,
    not the filler main has been holding), prints `returned`, and exits. -/
@[export lean_irq_entry]
def entry (x : UInt8) : World :=
  let w := initWorld x
  let w := semiPutc 105 w                 -- "init\n"
  let w := semiPutc 110 w
  let w := semiPutc 105 w
  let w := semiPutc 116 w
  let w := semiPutc 10 w
  let filler := swapWorld w               -- lose the world to the cell
  let f := nvicEnable 13 filler           -- NVIC steps run ON THE FILLER:
  let f := nvicPend 13 f                  -- ordered effects without ownership
  let w := swapWorld f                    -- resume WITH THE ISR'S WORLD
  let w := semiPutc 114 w                 -- "returned\n"
  let w := semiPutc 101 w
  let w := semiPutc 116 w
  let w := semiPutc 117 w
  let w := semiPutc 114 w
  let w := semiPutc 110 w
  let w := semiPutc 101 w
  let w := semiPutc 100 w
  let w := semiPutc 10 w
  semiExit 0 w                            -- park (default) / exit 0 (test)

end LeanBareMetal.Irq
