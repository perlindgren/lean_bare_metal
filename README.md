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
make lean-irq-run   # -> "init", "irq", "returned", parked
make lean-irq-test  # headless: same three lines, exit 0
```

The choreography: main prints `init`, swaps the world into a C-owned
cell (so main holds only a filler token — it has *lost* the world),
configures IRQ13 in the NVIC (priority + `ISER0`) and pends it in
software (`ISPR0` set-pending). The core vectors the exception through
the table slot into the C trampoline `lean_irq13_isr`, which calls the
exported Lean handler — **no arguments, no return value** in the C ABI
(Lean type `Unit → UInt8`; the unboxed byte is what "void" looks like to
a compiler without effects). The handler steals the world from the cell,
prints `irq` through it, swaps it back, and *returns*; main resumes at
the pend, swaps the world back out (it is the ISR's world — ownership
tracked through the theft), prints `returned`, and exits/parks.

Requirements: elan/lake on PATH; the `lean-toolchain` file pins the
toolchain version used to derive `LEANTC` (headers come from the elan
install; the runtime `.c` sources are not shipped with it, hence
`device/lean_rt.c`).

Device-module rules (`LeanBareMetal/Device.lean`): no `List`/`Array`/
`String`/IO/deriving (they reference compiled `Init` code we cannot produce
for ARM); values stay under 2^30 so bignum fallbacks remain dead code.

## Layout

```
src/main.c        hello-world demo (semihost output)
src/startup.c     vector table, Reset_Handler (.data copy, .bss zero), exit
src/semihost.h    bkpt 0xAB semihosting wrappers (putc/puts/exit)
linker/           lm3s6965evb.ld — matches the QEMU machine's memory map
gdb/gdbinit       attach script used by `make gdb`
LeanBareMetal/    Lean 4 library (Basic: verified sieve; Machine: toy ISA
                  semantics; Device: cross-compiled firmware subset;
                  Rt/Alloc.lean: the proven allocator spec)
device/           lean_rt.c (mini runtime + recycling allocator),
                  lean_shims.c (semihost externs + counters),
                  lean_irq.c (NVIC bridges + world cell + ISR trampoline),
                  device_main.c / irq_main.c (the two boot glues)
Main.lean         host entry point (prints the two verified examples)
Makefile          C build / run / debug / gdb / test + lean / lean-run / lean-test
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
