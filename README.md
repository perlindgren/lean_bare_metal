# lean_bare_metal

Minimal bare-metal C for **Cortex-M3**, running on **QEMU** (`lm3s6965evb`,
TI Stellaris LM3S6965 Evaluation Board), with a complete **gdb** workflow.

The demo is pure code execution: no peripheral/device emulation. Console
output and program stop use **semihosting** — a `bkpt 0xAB` trap that QEMU
services directly at the CPU level.

## Why lm3s6965evb

- Best-documented bare-metal QEMU target (used by the Rust embedded book
  and a large body of C tutorials).
- Trivial memory map, matched by `linker/lm3s6965evb.ld`:
  - 256K flash at `0x0000_0000` (vector table + code)
  -  64K SRAM at `0x2000_0000` (data/bss/stack, MSP starts at top)
- `-kernel firmware.elf` loads and boots the ELF correctly, no hacks.

Other M3/M4 options if you later want them: `mps2-an385`/`mps2-an386`
(ARM's own reference platforms), `netduinoplus2` (STM32F4, M4) — each
needs its own linker script for the memory map.

## Requirements

```
sudo pacman -S --needed arm-none-eabi-gcc arm-none-eabi-newlib gdb
```

Arch's stock `gdb` is multi-arch and speaks to QEMU's ARM gdbstub
(`set architecture arm` is in `gdb/gdbinit`).

## Usage

```sh
make          # build -> build/firmware.elf / .bin / .map
make run      # run in QEMU; program parks at the end, QEMU stays up
make test     # headless smoke test (semihost-exit variant, asserts + exit code)
make gdb      # THE DEBUGGER WORKFLOW: attach to gdbstub on 127.0.0.1:1234;
              # if nothing is listening, starts a paused QEMU itself and
              # kills it when gdb quits
make debug    # optional: run the paused QEMU yourself (terminal 1), then
              # `make gdb` attaches to it from terminal 2
```

`make debug` starts QEMU with `-S` (halt at reset) and `-s`
(= `-gdb tcp::1234`). `make gdb` runs `gdb build/firmware.elf
-x gdb/gdbinit`, which connects, `load`s the image, and sets a breakpoint
in `main`.

Handy once attached:

```
(gdb) c                  # run to main
(gdb) reload             # rebuild + load new image into the live QEMU,
                         # reset core, re-break at main (works any time --
                         # the default build parks instead of quitting QEMU)
(gdb) si / ni            # step one instruction / one source line
(gdb) p guard            # RAM variable
(gdb) x/8xw $sp          # peek the stack
(gdb) info registers     # core register dump
(gdb) watch guard        # break on write
(gdb) c                  # finish -> program parks in a WFI loop (QEMU lives)
```

## Lean on metal

Lean 4 compiles to C (`lake build` writes `.lake/build/ir/**/*.c`), and that
C cross-compiles for Cortex-M3 essentially unmodified. This repo carries a
minimal runtime port so a **Lean-compiled program runs on the same QEMU
board** as the C demo:

```sh
make lean        # lake build of LeanBareMetalDevice + cross-compile + link
make lean-run    # run the Lean firmware on QEMU  -> "42", "055", parked
make lean-test   # headless: expect "42", "055", RECYCLE ASSERT PASS, exit 0
```

Pipeline: `LeanBareMetal/Device.lean` -> generated `Device.c` ->
`arm-none-eabi-gcc` + `device/lean_rt.c` (~300 lines: **recycling**
allocator over a pool carved into per-size-class regions with LIFO free
lists, refcount release protocol, lazy-global once cells, traps for the
dead bignum fallbacks) + `device/lean_shims.c` (semihosting externs +
allocator counters) + shared `src/startup.c` -> ~5 KB Thumb image.

`make lean-test` is the allocator's conformance test: the firmware prints
`42`, builds a 10-node `UInt32` list, folds it (every node freed), prints
the sum `055`, then the shim checks the counters —

```
42
055
allocs=12 frees=12 fresh=10     # everything allocated came back;
RECYCLE ASSERT PASS             # 10 blocks reused via LIFO
```

### The allocator, spec-first

`LeanBareMetal/Rt/Alloc.lean` specifies and **proves** the block service
the C code implements: per-class regions + per-class bump + per-class LIFO
reuse, with freshness, in-bounds, no-overlap (`live_disjoint_same`,
`demo_disjoint`), LIFO reuse order (`alloc_lifo`, `traceDemo` exhibits
`[32, 48, 48, 32]`), totality, and the release invariant. `#print axioms`
is clean (propext/Quot.sound/Classical.choice only). `device/lean_rt.c`
is then written to match, and `make lean-test` checks the artifact against
the spec's observable consequences (rung 0 of the verification ladder;
later rungs: in-C assertions, refinement proofs).

Allocator debugging: `make BUILD=build/trace EXTRACFLAGS=-DRT_TRACE lean`
builds a variant that traces every alloc (`A sz=… -> ptr`), free-list push
(`P cls=… blk=… tag=… nobj=…`) and fast-path free (`f ptr`) to the
semihost console.

### Interrupts: a Lean function on the vector table

`LeanBareMetal/Irq.lean` builds a second firmware (`firmware-irq.elf`)
whose `World` token is *stolen across an exception boundary*:

```sh
make lean-irq-run   # -> "init", "irq", "irq", "returned", parked
make lean-irq-test  # headless: same lines, exit 0
```

The choreography: main prints `init`, swaps the world into a C-owned
cell (so main holds only a filler token — it has *lost* the world),
configures IRQ13 in the NVIC (priority + `ISER0`) and pends it twice
(`ISPR0` set-pending). The hardware takes the exception each time, and
**the C trampoline owns the world handshake**: `lean_irq13_isr` steals
the live token from the cell, calls the exported Lean handler *as the
plain function on the token that it is*, and swaps the handler's final
token back for main. The handler's type — `Eff Unit`, whnf
`World → World` — is the unboxed C ABI `uint8_t (uint8_t)` itself:

```lean
@[export lean_irq_handler]
unsafe def irqHandler : Eff Unit :=
  println "irq"
```

Because the body mentions its argument, codegen has no closed term to
freeze — every interrupt runs the full chain. (The earlier no-argument
handler *was* a closed term: memoized into a `lean_uint8_once` cell, it
printed once and swallowed the second pend — the float-gotcha below,
live at an interrupt boundary. See git f6f0f44.) Main's second
`swapWorld` resumes the chain *with the ISR's world*, prints
`returned`, and exits/parks.

`LeanBareMetal/Eff.lean` is the device-effect monad that hides the
world-passing: `Eff α` *is* the wire (`World → World`), so `do` blocks
lower to exactly the hand-written `let w := ...` chain — verified in
generated C: no pairs, closures, or allocations; the `@[inline]`s are
load-bearing. Deliberately *not* `StateM World`: its per-statement pair
allocation is banned on this device, and in an ISR absolutely. The one
price is a `bind` whose carrier cannot produce its `α`, so it hands the
continuation an unspecified junk value (the `unsafe` tax; never
inspected — every action is `Eff Unit`). `println` walks a `String`'s
bytes through a C bridge (`lean_semi_puts`) that reads the flash-static
string object in place — see the `s.bytes` gotcha below for why not in
Lean.

Requirements: elan/lake on PATH; the `lean-toolchain` file pins the
toolchain version used to derive `LEANTC` (headers come from the elan
install; the runtime `.c` sources are not shipped with it, hence
`device/lean_rt.c`).

VS Code (optional, but this is where format-on-save lives): the repo
commits `settings.json`/`extensions.json`/debug configs; the one
machine-local piece is the lean-fmt LSP registration (absolute paths —
the proxy extension does no variable expansion), generated by
`make vscode` after `lake build` has built the `lean-fmt` dependency.
The `extensions.json` recommendations prompt installation of
`leanprover.lean4` + `mjmorales.generic-lsp-proxy`.

Device-module rules (`LeanBareMetal/Device.lean`): no `List`/`Array`/
`String`/IO/deriving (they reference compiled `Init` code we cannot produce
for ARM); values stay under 2^30 so bignum fallbacks remain dead code.
(`String` entered the device vocabulary later, deliberately: literals
are *static* objects, and `lean_semi_puts` reads them without ever
copying — see the `s.bytes` gotcha.)

### RTIC: tasks and resources, codegen written by hand

`LeanBareMetal/Rtic.lean` is the third Lean firmware
(`firmware-rtic.elf`): the canonical RTIC shared-counter app with the
output RTIC's procedural macro would generate *written by hand*, so the
target is agreed before automating it.

```sh
make lean-rtic-run   # -> init / t1 pre / t2 1 / t1 post / idle count 1, parked
make lean-rtic-test  # headless: exact console SEQUENCE (not just lines), exit 0
```

Task = interrupt = one NVIC priority level; NVIC preemption IS the
scheduler. `init` runs alone (before any ISER write — protocol-free by
construction) and fills the resource pool: `COUNT`, a C global touched
only through world-threaded externs, so no Lean value ever materializes
and nothing allocates. `task1` (IRQ13, level 2) runs `lock 1 { COUNT++ }`
then pends task2 — which *preempts it* (IRQ14, level 1; top user of
COUNT, hence DIRECT access, no lock) — and prints `t2 1`: the locked
increment crossed the preemption edge upward. Idle (thread mode, lowest)
prints the final COUNT under the same ceiling. The console trace is the
static **DMA trace** for COUNT: order of execution dynamic (NVIC
decides), order of memory effects static (the analysis decides) — the
distinction that makes it concurrency-safe.

`lock` is the BASEPRI ceiling protocol as an endomorphism sandwich
(`basepri c; act; basepri 0`) with the ceiling *computed* — `max` of the
resource's user priorities, never chosen. The `Rtic.lean` header is the
full protocol doc — proof obligations, the LIFO claim protocol (live
claims always form the exception stack; admissible concurrency = stack
levels with disjoint claim sets), the deadlock-freedom argument (claims
never wait; masking is not holding-and-waiting), and the configuration
the generator must REFUSE to emit (a resource shared at level 0:
BASEPRI 0 means masking-disabled, level 0 cannot be gated).

### Where this goes next

1. **A third task with disjoint resources** — to make the admissible
   concurrency (overlapping stack levels, disjoint claim sets, no lock
   anywhere) observable in a console trace.
2. **The generator rung** — a dependency-tracked `lake exe` (a build
   step, NOT a macro writing files) synthesizing `Rtic.lean`'s
   GENERATED SECTION from task/resource declarations: compute ceilings,
   derive DMA traces, reject the level-0 case (its first negative test).
   The ambition is a *typed* analysis — ceilings as indices, claims as
   indexed capabilities — not just emitted glue; RTIC keeps its
   analysis in macro codegen outside the type system, and Lean can do
   better.
3. **Retire the junk-`α` `bind`** (the `Eff` monad's `unsafe` tax, see
   `Eff.lean`) if the typed analysis supplies honest capability
   structure to replace it.

## Layout

```
src/main.c        hello-world demo (semihost output)
src/startup.c     vector table, Reset_Handler (.data copy, .bss zero), exit
src/semihost.h    bkpt 0xAB semihosting wrappers (putc/puts/exit)
linker/           lm3s6965evb.ld — matches the QEMU machine's memory map
gdb/gdbinit       attach script used by `make gdb`
LeanBareMetal/    Lean 4 library (Basic: verified sieve; Machine: toy ISA
                  semantics; Device: cross-compiled firmware subset;
                  Eff: device-effect monad (hides world-passing);
                  Irq: NVIC handler on the vector; Rtic: RTIC scheduler
                  demo; Rt/Alloc.lean: the proven allocator spec)
device/           lean_rt.c (mini runtime + recycling allocator),
                  lean_shims.c (semihost externs + counters + puts
                  bridge), lean_irq.c (NVIC bridges + world cell + ISR
                  trampoline), lean_rtic.c (RTIC scheduler: resource
                  pool, BASEPRI ceiling, task trampolines),
                  device_main.c / irq_main.c / rtic_main.c (boot glues)
Main.lean         host entry point (prints the two verified examples)
Makefile          C build / run / debug / gdb / test; lean / lean-irq /
                  lean-rtic (each with -run / -test / -debug / -gdb);
                  fmt / fmt-check (lean-fmt via lake)
```

## Notes & gotchas (learned the hard way)

- Armv7-M semihosting differs from A-profile:
  - `SYS_WRITEC` is `0x03` (not `0x07`, which is `READ0`), and takes the
    *address* of the character in `r1`.
  - `SYS_EXIT` (`0x18`) takes the Angel reason `0x20026`
    (`ADP_Stopped_ApplicationExit`) *directly in `r1`* — not a pointer to a
    `{reason, code}` block. QEMU maps that to exit code 0.
- `make run` output goes to the terminal via `-nographic`; there is no
  UART involved, so do not look for `ttyS`/UART base addresses.
- QEMU's gdbstub `load` works because the flash region in the machine
  model is RAM-backed, so gdb can write the image.
- `-s` binds **IPv4 only**; `target remote localhost:1234` may resolve to
  `::1` and hang until timeout ("could not connect: Connection timed
  out"). Always use `127.0.0.1` (done in `gdb/gdbinit`).
- **Program completion never kills QEMU in default builds.** `semihost_stop()`
  (C) and `lean_semi_exit` (Lean) park in a `wfi` loop by default; only the
  `make test`/`lean-test` variant (`-DFIRMWARE_SEMIHOST_EXIT`, built into
  `build/test/`) terminates the emulator, so headless tests still get an
  exit code. The two variants live in separate build trees on purpose —
  flag-dependent objects never mix.
- "Nothing on :1234" is now non-fatal: `make gdb` starts its own paused
  QEMU and cleans it up on exit. `make debug` remains for the classic
  two-terminal setup.
- **Lean extern calls are treated as pure -- there is no effect attribute**
  in v4.34.1 (the Lean-3-era `exn`/`io` attributes no longer exist), so
  `let _ := semiPutc x; ...` is dead-code-eliminated (gdb confirmed the
  erased digit-puts in the firmware). `LeanBareMetal/Device.lean` uses
  world-passing style (an abstract `World` token threaded through every
  effect, the `RealWorld` idea in miniature) so ordering and liveness are
  explicit in the types.
- Lean on metal only links because `Device.lean` is deliberately narrow
  (scalars, no collections/IO/deriving). Widen it and you will start
  seeing `l_*` symbols -- compiled `Init` code we cannot produce for ARM
  from the elan toolchain alone.
- **Every closed let-binder gets floated into a memoized `lean_obj_once`
  static that the runtime holds forever.** `let l := create 10` in `entry`
  looked dynamic but was closed -- on device the list was built once and
  never freed (allocs=10 frees=0). Only a genuine data dependency on an
  opaque value defeats this: `callCreate` seeds its list values with
  `w.stamp`, and `entry` threads its C-supplied argument `x` through
  `initWorld x` so nothing downstream is closed. When the recycle test
  says `frees < allocs`, suspect floating before suspecting the allocator.
- Same float law, live at an interrupt boundary: a handler of type
  `Unit → UInt8` whose body never mentions its argument is a *closed
  effect chain* -- memoized into a once-cell, it ran once and the second
  pend printed nothing. The cure is semantic, not a hack: the exported
  handler IS a `World → World` function (the trampoline passes the
  stolen token), so the chain is open by construction.
- A `String`'s `s.bytes` is NOT a field peek: it codegens to
  `lean_string_to_utf8`, which COPIES into a fresh `ByteArray` per call
  (allocation -- banned in an ISR -- and a symbol the minimal runtime
  link does not carry). Hence `lean_semi_puts`: C walks the flash-static
  `lean_string_object` (`m_rc = 0`, "permanent") in place.
- **BASEPRI's zero means "masking disabled"** -- level 0 can never be
  gated, so a resource shared with a priority-0 task is unsatisfiable
  under the ceiling protocol. That is a build-time refusal (generator
  error), never a runtime state.
- The multi-arch stock `gdb` misreads *symbolic* expressions for this
  target (`p g_irq_count` says 0; `dprintf` with `$psr & 0x1ff` errors
  "not a number or boolean"). `arm-none-eabi-nm` for addresses, then raw
  `x/1wx 0x20000…` -- those are always right.
- lean-fmt (`make fmt` / `fmt-check`, the same engine backs VS Code
  formatting via a generic-lsp-proxy) refuses to format a file that
  fails to elaborate, and NEVER re-indents: in Lean, leading whitespace
  is syntax, so indentation bugs are yours alone.
- Software-pending an IRQ: write the IRQ bit to **`NVIC ISPR0`**
  (`0xE000_E200`), not `STIR` (`0xE000_E000`). QEMU 11.1.3 accepts the
  STIR write silently and never pends it; the ISPR bit triggers as
  specified. Both are "set pending" — ISPR is the portable path.
- The free-list link must be written *into* the block before it becomes
  the head (`*(void **)p = r->free_head;` then `r->free_head = p;`). A
  freed block's old payload is **not** a link: skipping that write made
  the pop run off the end of the recycled chain into stale constructor
  data and hand `lean_box(0)` -- literally the pointer `1` -- back to
  `lean_alloc_ctor`, tripping a `lean_ctor_set` field assert much later.
- lean.h ABI on this target, verified byte-by-byte against the compiler
  (host and ARM agree): header is `[0..3] m_rc, [4..5] m_cs_sz, [6]
  m_other (ctor field count), [7] m_tag`; `lean_set_st_header`'s merged
  halfword store is endian-correct, there is *no* tag/num_objs swap.
  `lean_dec_ref_cold` receives `rc == 1` (the fast path does not
  decrement first); `lean_mark_persistent` pins `rc = 0` forever, which
  is how the interned `nil` and the once-cell globals stay alive.
