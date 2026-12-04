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
    * The handler body must NOT be a closed term: codegen would freeze it
      in a `lean_uint8_once` cell and only the FIRST interrupt would
      print. The `unsafeCast x` seed (see `irqHandler`) breaks the
      closedness, so every interrupt re-runs the full chain -- no hidden
      cached state, same lesson as `entry`'s `x` and the Device demo.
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
@[extern "lean_irq_enable"]
opaque nvicEnable : UInt8 → World → World

@[extern "lean_irq_pend"]
opaque nvicPend : UInt8 → World → World

/-- The world cell (C: `device/lean_irq.c`): exchange the C-owned world
    token for the argument. Whoever calls it owns what comes out and no
    longer owns what went in. -/
@[extern "lean_world_swap"]
opaque swapWorld : World → World

/-- The interrupt handler attached to the vector table via the C
    trampoline: no arguments, no return value in the C ABI. It steals the
    world from the cell, prints `irq`, returns the world, and RETURNS --
    the exception frame unwinds and main resumes. Runs IN FULL on every
    interrupt: nothing here preserves state.

    Why `fun x` + `unsafeCast` instead of `fun _`: codegen assumes an
    `opaque` extern is pure, so a body built only of constants
    (`swapWorld default`, literal bytes) is a CLOSED term and Lean freezes
    the whole effect chain in a `lean_uint8_once` cell -- the second
    interrupt then returns the cached byte without printing (this exact
    firmware used to do that). The cached byte IS hidden state. The only
    way to tell codegen "this is a per-call computation" is a data
    dependency on the call's input, and the handler's only input is the
    `()` the trampoline passes. `unsafeCast x : UInt8` is not a
    reinterpretation of foreign bits -- it reveals the numeric content of
    the small object `lean_box(0)`, which is exactly 0 -- so
    `swapWorld ⟨seed⟩` is byte-identical at runtime to `swapWorld default`
    (`World.mk 0`); it is merely not statically constant, which is the
    whole point. (Verified in generated C: the body now lowers to the raw
    swap/putc chain with no once-cell.) -/
@[export lean_irq_handler]
unsafe def irqHandler : Unit → UInt8 := fun x =>
  let seed : UInt8 := unsafeCast x -- runtime-only: codegen cannot fold this coercion
  let w := swapWorld ⟨seed⟩ -- steal: cell's world out, filler in
  let w := semiPutc 105 w -- 'i'
  let w := semiPutc 114 w -- 'r'
  let w := semiPutc 113 w -- 'q'
  let w := semiPutc 10 w -- '\n'
  let filler := swapWorld w -- give the world back
  filler.stamp -- keeps the chain live; C ignores it

/-- The C entry point (`uint8_t lean_irq_entry(uint8_t)`):
    print `init` -> swap the world into the cell -> arm IRQ13 -> software
    pend. The pend preempts right there; the ISR prints `irq` and returns;
    main resumes, swaps the world back (it is the world the ISR returned,
    not the filler main has been holding), prints `returned`, and exits. -/
@[export lean_irq_entry]
def entry (x : UInt8) : World :=
  let w := initWorld x
  let w := semiPutc 105 w -- "init\n"
  let w := semiPutc 110 w
  let w := semiPutc 105 w
  let w := semiPutc 116 w
  let w := semiPutc 10 w
  let filler := swapWorld w -- lose the world to the cell
  let f := nvicEnable 13 filler -- NVIC steps run ON THE FILLER:
  let f := nvicPend 13 f -- ordered effects without ownership
  let f := nvicPend 13 f -- ordered effects without ownership
  let w := swapWorld f -- resume WITH THE ISR'S WORLD
  let w := semiPutc 114 w -- "returned\n"
  let w := semiPutc 101 w
  let w := semiPutc 116 w
  let w := semiPutc 117 w
  let w := semiPutc 114 w
  let w := semiPutc 110 w
  let w := semiPutc 101 w
  let w := semiPutc 100 w
  let w := semiPutc 10 w
  semiExit 0 w -- park (default) / exit 0 (test)

end LeanBareMetal.Irq
