# lean_bare_metal

Minimal bare-metal C for **Cortex-M3**, running on **QEMU** (`lm3s6965evb`,
TI Stellaris LM3S6965 Evaluation Board), with a complete **gdb** workflow.

The demo is pure code execution: no peripheral/device emulation. Console
output and program exit use **semihosting** — a `bkpt 0xAB` trap that QEMU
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
make run      # run in QEMU; semihosting prints + exits for us
make test     # headless smoke test (build + run + assert output)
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
(gdb) si / ni            # step one instruction / one source line
(gdb) p guard            # RAM variable
(gdb) x/8xw $sp          # peek the stack
(gdb) info registers     # core register dump
(gdb) watch guard        # break on write
(gdb) c                  # finish -> semihost SYS_EXIT quits QEMU
```

## Layout

```
src/main.c        hello-world demo (semihost output)
src/startup.c     vector table, Reset_Handler (.data copy, .bss zero), exit
src/semihost.h    bkpt 0xAB semihosting wrappers (putc/puts/exit)
linker/           lm3s6965evb.ld — matches the QEMU machine's memory map
gdb/gdbinit       attach script used by `make gdb`
Makefile          build / run / debug / gdb / test / clean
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
- "Nothing on :1234" is now non-fatal: `make gdb` starts its own paused
  QEMU and cleans it up on exit. `make debug` remains for the classic
  two-terminal setup.
