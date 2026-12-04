/-
  RTIC (Real-Time Invariant Concurrency) in the Lean idiom -- demo #1,
  the canonical shared-counter app, with the GLUE WRITTEN BY HAND.

  RTIC's contract, and its mapping onto what this repo has already built:

    RTIC concept          here
    ------------------    -------------------------------------------------
    #[init]               `initBody` -- runs in main context BEFORE any
                          IRQ is unmasked, so it needs no protocol; its
                          "return" fills the resource pool (C globals).
    #[idle]               `idleBody` -- the thread-mode continuation of
                          main; lowest hardware priority by construction.
                          (Deviation: RTIC idle is `loop {}`; ours ends in
                          semiExit -- park build parks, test build exits.
                          The stop is the observable; the loop is folklore.)
    #[task(binds, prio)]  `task1Body`/`task2Body` -- exported `Eff Unit`,
                          i.e. `uint8_t (uint8_t)`: exactly what a vector
                          trampoline calls. 1 task : 1 IRQ : 1 NVIC priority
                          level; NVIC preemption IS the scheduler.
    resources             pool-backed u32 `COUNT` in device/lean_rtic.c,
                          read/written through world-threaded externs. Data
                          flows through the POOL (C memory), never through a
                          Lean value -- so no pair, no alloc, no unboxing
                          anywhere. (RTIC passes `&mut` params; the handles
                          become typed once the macro synthesizes them --
                          for now the extern bridges ARE the handles.)
    priority analysis     hand-done below (the DMA table); later the lake
                          step computes it and emits this whole file.
    `resource.lock(..)`   `lock ceiling act` -- BASEPRI ceiling protocol:
                          raise BASEPRI to the resource's ceiling priority,
                          run the action, restore. An endomorphism sandwich,
                          so it lives in `Eff` with no value plumbing.

  Priority assignment (LM3S: 3 implemented bits, level p sits at p << 5):
    thread mode (init's caller, idle) ... below every IRQ (execution prio 0)
    task1 = IRQ13, level 2  (IPR 0x40)
    task2 = IRQ14, level 1  (IPR 0x20)   -- strictly higher than task1

  Static resource analysis for COUNT (the RTIC DMA table, by hand):
    users: init (pre-arm), t1 @ 2, t2 @ 1, idle (thread mode)
    ceiling(COUNT) = 1 (the highest task priority among its users)
    * t2  -- sole highest-priority user: direct access (cannot be preempted
             by anything that touches COUNT while inside its body)
    * t1, idle -- below the ceiling: must `lock 1` (BASEPRI 0x20 blocks
             IRQ14's 0x20 and IRQ13's 0x40; the current handler is
             unaffected, only NEW exceptions are held)
    * init -- runs before ISER writes: nothing can preempt it
    DMA trace for COUNT -- deliberately NOT a claim that execution is
    sequential (t2 nests inside t1; anything outside a lock runs in
    fully preemptive concurrency). The claim is only about the ACCESS
    SEQUENCE of this one resource: every body's access sites are fixed
    syntactically, and the BASEPRI protocol at the below-ceiling users
    forces every runtime interleaving to land on one statically known
    total order:
        init.set  ≺  t1.incr  ≺  t2.print  ≺  idle.print
    That is what "concurrency-safe" buys here: the ORDER OF EXECUTION is
    dynamic (NVIC decides when handlers run); the ORDER OF MEMORY EFFECTS
    is static (the analysis decides what races could exist -- none can).
    The bracketed inner sequence is NESTED preemption: task2 takes the
    exception inside task1's `pend 14` (dsb;isb makes the core sample ISPR
    there), runs to `bx lr`, and task1 resumes at its next instruction.

  Claim protocol -- the shape of what may run in parallel. A `lock` is
  NOT a spinlock: raising BASEPRI never waits, it removes the contenders
  while the claim is held (a wait-free claim -- masking, not locking).
  Nothing ever "holds and waits", so deadlock/lock-ordering/priority-
  inversion are not avoided by policy but unrepresentable. Claims open
  and close inside a task's own exception frame, frames nest by hardware
  (bx lr unwinds LIFO), so LIVE CLAIMS ALWAYS FORM A STACK: claims nest,
  never cross. The admissible concurrency is then exactly: stack levels
  with disjoint claim sets ([idle, t1, t2] overlap here) -- and a shared
  resource serializes its users by exclusion, not by waiting (the COUNT
  baton moves UP the stack: t1's sandwich closes before its pend, t2
  enters as top user -- that release is what enables the preemption).
  The world cell is the degenerate case: a resource claimed for the WHOLE
  body at every level -- which is exactly why t2 finds filler mid-nest
  (LIFO exclusion answered with a stand-in, not a spin).

  The analysis IS the safety story -- ceilings are COMPUTED, never
  chosen: ceiling(r) = max { priority(u) | u accesses r } (level 1 for
  COUNT), carrying two proof obligations: every below-ceiling access sits
  inside lock(ceiling(r)), and the ceiling-level user needs no lock (no
  sharer can preempt it). Satisfied, access is race-free AND
  deadlock-free twice over: (1) here, claims never wait -- masking is not
  holding-and-waiting, so no cycle can even form; (2) in blocking PCP
  variants generally, a task is blocked only by strictly HIGHER pre-
  computed ceilings than what it holds, so the wait chain is monotone and
  a circle of waiters cannot close -- a theorem about static numbers,
  which is why the numbers must be static. Wrong numbers fail in ways a
  build can still see: too LOW a ceiling is a race (unsound analysis),
  too HIGH costs response time (schedulability), and an UNSATISFIABLE
  one -- a resource shared with a level-0 task, since BASEPRI = 0 means
  "masking disabled" and can never gate level 0 -- is not a runtime state
  at all: the generator must REFUSE to emit it. Deadlock is not prevented
  at runtime; it is not a representable runtime state.

  World threading across all this (the honest fine print): each trampoline
  does the Irq-demo handshake (steal from the cell, run, swap back), and
  idle is handed the cell's live world by rtic_main. With nesting, the
  inner task (t2) finds only the filler in the cell -- task1 had already
  stolen the live token -- so t2's chain is LOCAL, and the global order
  above is carried by hardware (NVIC preemption) plus the POOL (incr
  happens-before t2's print by construction). This matches RTIC itself:
  in RTIC the DMAs come from the priority analysis, not from any token
  passing; the world keeps each body sequential to codegen and stitches
  the main-level timeline (init ≺ t1 ≺ idle) by data dependency.

  Verification contract after edits (see Irq.lean for the base protocol):
  generated Rtic.c has no lean_alloc/pair/once/apply in task bodies; on
  device the console must show `t2 1` (the resource carried t1's increment
  across the preemption edge) and `idle count 1`; gdb witnesses
  g_t1_hits = g_t2_hits = 1, g_res_count = 1, g_world_cell = 0 at park.
-/
import LeanBareMetal.Device
import LeanBareMetal.Eff

namespace LeanBareMetal.Rtic

open LeanBareMetal.Device
open LeanBareMetal.Eff

-- ============================================================================
-- GENERATED SECTION -- everything below the banner except `*Body` is what
-- the (future) lake macro emits from the task/resource declarations.
-- ============================================================================

/-- Resource COUNT -- the pool cell in device/lean_rtic.c, addressed by
    these bridges and nothing else. -/
@[extern "lean_rtic_count_set"]
opaque countSet : UInt32 → World → World

@[extern "lean_rtic_count_incr"]
opaque countIncr : World → World

@[extern "lean_rtic_count_print"]
opaque countPrint : World → World

/-- Arm one hardware task: priority LEVEL (0..7, top-aligned in C) and
    unmask. The 1-1-1 binding task : IRQ : priority lives here. -/
@[extern "lean_rtic_enable"]
opaque arm : UInt8 → UInt8 → World → World

/-- Software trigger (ISPR + dsb;isb): the core takes the exception -- and,
    if its priority is strictly higher than the current execution priority,
    PREEMPTS -- inside this call. -/
@[extern "lean_rtic_pend"]
opaque pend : UInt8 → World → World

/-- BASEPRI ceiling switch: block exceptions at level ≥ `p` (0 = unblock
    all). The entire critical-section protocol of RTIC is this one shim. -/
@[extern "lean_rtic_basepri"]
opaque basePri : UInt8 → World → World

/-- The world cell (own copy in lean_rtic.c; the rtic image does not link
    lean_irq.o). Trampolines and rtic_main handshake through it. -/
@[extern "lean_world_swap"]
opaque swapWorld : World → World

/-- RTIC `lock`: run `act` under the resource's priority ceiling, so no
    higher (or equal) priority task can preempt the access. Pure
    endomorphism sandwich -- the RTIC lock closure yields `()` anyway,
    our `Eff` carrier needs no values to express it. (`unsafe`: do-notation
    needs the `Eff` monad instance, which carries the junk-`α` tax.) -/
@[inline]
unsafe def lock (ceiling : UInt8) (act : Eff Unit) : Eff Unit := do
  liftW (basePri ceiling)
  act
  liftW (basePri 0)

-- ----------------------------------------------------------------------------
-- USER SECTION -- in RTIC these are the `#[init] / #[task] / #[idle]` fns
-- the programmer writes; here they wear no attributes yet (that is the
-- macro's job), but they already have RTIC's shape: plain bodies naming
-- resources, no world, no glue.
-- ----------------------------------------------------------------------------

/-- #[init] -- runs alone (nothing unmasked yet). Its "return value" is
    the initialized pool; the last statement is the RTIC runtime's own
    "enable interrupts, hand the world to the scheduler" step. -/
unsafe def initBody : Eff Unit := do
  println "init"
  liftW (countSet 0)
  arm 13 2 -- task1: IRQ13 at level 2
  arm 14 1 -- task2: IRQ14 at level 1 (strictly higher)
  swapWorld -- deposit the live world; tasks/idle take it from the cell

/-- #[task(binds = "IRQ13", priority = 2, resources = [COUNT])] -/
unsafe def task1Body : Eff Unit := do
  println "t1 pre"
  lock 1 do -- COUNT's ceiling is 1; t2 may preempt anywhere else
      liftW countIncr
  pend 14 -- trigger task2 -- it PREEMPTS the rest of this body
  println "t1 post" -- ...and this runs after task2 returned

/-- #[task(binds = "IRQ14", priority = 1, resources = [COUNT])] --
    highest-priority user of COUNT: DIRECT access, no lock needed. -/
unsafe def task2Body : Eff Unit := do
  putStr "t2 "
  liftW countPrint -- must print 1: t1's locked incr precedes by the DMA order
  putc 10

/-- #[idle] -- thread mode, preemptible by everything: its COUNT read also
    runs under the ceiling. -/
unsafe def idleBody : Eff Unit := do
  putStr "idle count "
  lock 1 do
      liftW countPrint
  putc 10
  liftW (semiExit 0) -- the deliberate deviation: stop observably

-- ----------------------------------------------------------------------------
-- GENERATED exports -- the C ABI the trampolines and rtic_main call. The
-- tasks export AS their type (`Eff Unit` whnfs to `World → World`, the
-- unboxed `uint8_t (uint8_t)`); init/idle run from plain C main context,
-- so they take the seed and return the final token.
-- ----------------------------------------------------------------------------

@[export lean_rtic_init]
unsafe def initExport (x : UInt8) : World :=
  initBody.run ⟨x⟩

@[export lean_rtic_task1]
unsafe def task1 : Eff Unit :=
  task1Body

@[export lean_rtic_task2]
unsafe def task2 : Eff Unit :=
  task2Body

@[export lean_rtic_idle]
unsafe def idleExport (x : UInt8) : World :=
  idleBody.run ⟨x⟩

end LeanBareMetal.Rtic
