# Bare-metal Cortex-M3 for QEMU lm3s6965evb
#
#   make            build firmware (PARK variant)
#   make run        run in QEMU
#   make debug      start QEMU paused with gdbserver on :1234
#   make gdb        attach gdb (self-starts QEMU if nothing is listening)
#   make test       headless smoke test
#
# Program completion never kills QEMU in the default (PARK) build: the
# program parks in a WFI loop when it runs out of work, so gdb sessions
# survive. `make test` / `make lean-test` build a separate variant with
# -DFIRMWARE_SEMIHOST_EXIT into build/test/ and assert on its exit code.
# See src/semihost.h (semihost_stop) and device/lean_shims.c.

CROSS    ?= arm-none-eabi-
CC       := $(CROSS)gcc
OBJCOPY  := $(CROSS)objcopy
SIZE     := $(CROSS)size
# Arch's stock `gdb` speaks the ARM gdbstub protocol too; prefer a
# dedicated cross-gdb when one exists.
GDB      ?= $(shell command -v arm-none-eabi-gdb 2>/dev/null || command -v gdb-multiarch 2>/dev/null || echo gdb)
QEMU     ?= qemu-system-arm
MACHINE  ?= lm3s6965evb

# Build tree is parameterized so the test variant (different -D flags)
# can live next to the interactive one without invalidating it.
BUILD       ?= build
EXTRACFLAGS ?=
TESTBUILD   := build/test
TESTDEFS    := -DFIRMWARE_SEMIHOST_EXIT

TARGET   := $(BUILD)/firmware
LDSCRIPT := linker/lm3s6965evb.ld
SRCS     := $(wildcard src/*.c)
OBJS     := $(SRCS:src/%.c=$(BUILD)/%.o)

CPUFLAGS := -mcpu=cortex-m3 -mthumb
CFLAGS   := $(CPUFLAGS) -std=c17 -Og -g3 \
            -Wall -Wextra -Werror \
            -ffreestanding -fno-builtin -fno-common \
            -ffunction-sections -fdata-sections \
            -MMD -MP $(EXTRACFLAGS)
LDFLAGS  := $(CPUFLAGS) -T $(LDSCRIPT) -nostdlib -nostartfiles \
            -Wl,--gc-sections -Wl,-Map=$(TARGET).map -Wl,--build-id=none

QEMUFLAGS := -machine $(MACHINE) -nographic -semihosting -kernel $(TARGET).elf

.PHONY: all run debug gdb test size clean

all: $(TARGET).elf $(TARGET).bin size

$(BUILD):
	mkdir -p $@

$(BUILD)/%.o: src/%.c $(LDSCRIPT) | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(TARGET).elf: $(OBJS) $(LDSCRIPT) | $(BUILD)
	$(CC) $(OBJS) $(LDFLAGS) -o $@

$(TARGET).bin: $(TARGET).elf
	$(OBJCOPY) -O binary $< $@

size: $(TARGET).elf
	$(SIZE) $<

run: all
	$(QEMU) $(QEMUFLAGS)

# Terminal 1: `make debug`  (QEMU halts at reset, waiting for gdb)
# Terminal 2: `make gdb`    (loads symbols, `load`s image, breaks at main)
#
# `make gdb` is self-healing: if nothing listens on :1234 it starts a
# paused QEMU itself and kills it again when gdb quits.
GDBPORT := 1234

debug: all
	$(QEMU) $(QEMUFLAGS) -S -s
	# QEMU is paused on :$(GDBPORT) -- run `make gdb` in another terminal

gdb: all
	@pidfile=build/qemu-gdb.pid; \
	echo ">> QEMU console (C demo) streams to build/qemu-console.log -- watch with: tail -f build/qemu-console.log"; \
	waited=0; \
	while ! ss -ltn "( sport = :$(GDBPORT) )" | grep -q LISTEN; do \
		if [ $$waited -eq 0 ] && [ ! -f $$pidfile ]; then \
			echo ">> no gdbstub on :$(GDBPORT) -- starting QEMU (paused at reset)"; \
			$(QEMU) $(QEMUFLAGS) -S -s > build/qemu-console.log 2>&1 & echo $$! > $$pidfile; \
		fi; \
		waited=$$((waited+1)); \
		if [ $$waited -gt 40 ]; then echo ">> FATAL: gdbstub never came up on :$(GDBPORT)"; \
			[ -f $$pidfile ] && kill $$(cat $$pidfile) 2>/dev/null && rm -f $$pidfile; exit 1; fi; \
		sleep 0.25; \
	done; \
	$(GDB) $(TARGET).elf -x gdb/gdbinit; rc=$$?; \
	if [ -f $$pidfile ]; then \
		kill $$(cat $$pidfile) 2>/dev/null; rm -f $$pidfile; \
		echo ">> closed the background QEMU it started"; \
	fi; \
	exit $$rc

test:
	@$(MAKE) --no-print-directory BUILD=$(TESTBUILD) EXTRACFLAGS="$(TESTDEFS)" all >/dev/null
	@out=$$($(QEMU) -machine $(MACHINE) -nographic -semihosting \
	         -kernel $(TESTBUILD)/firmware.elf 2>&1); rc=$$?; \
	echo "$$out"; \
	if [ $$rc -eq 0 ] && echo "$$out" | grep -q 'hello, world'; then \
		echo "TEST PASS"; \
	else \
		echo "TEST FAIL (exit $$rc)"; exit 1; \
	fi

clean:
	rm -rf build

-include $(OBJS:.o=.d)

# ---------------------------------------------------------------------------
# Lean-on-metal: Lean-compiled C running on the Cortex-M3
#
#   make lean        lake-build LeanBareMetalDevice, cross-compile its
#                    generated C + device runtime -> firmware-lean.elf
#   make lean-run    run it on QEMU (prints 42, then parks -- QEMU lives)
#   make lean-test   headless check: expect "42" and exit 0
#
# Needs elan/lake on PATH. The Lean side is kept separate from `all` on
# purpose: the C demo must stay buildable without a Lean toolchain.
# ---------------------------------------------------------------------------

LAKE     ?= lake
LEANVER  := $(shell sed -n 's|^leanprover/lean4:||p' lean-toolchain)
LEANTC   ?= $(HOME)/.elan/toolchains/leanprover--lean4---$(LEANVER)
LEAN_GEN := .lake/build/ir/LeanBareMetal/Device.c
IRQ_GEN  := .lake/build/ir/LeanBareMetal/Irq.c
LEAN_ELF := $(BUILD)/firmware-lean.elf
IRQ_ELF  := $(BUILD)/firmware-irq.elf

LEANCFLAGS := -mcpu=cortex-m3 -mthumb -Os -g3 -Wall -Wextra \
              -Isrc -I$(LEANTC)/include \
              -ffunction-sections -fdata-sections $(EXTRACFLAGS)
LEANLDFLAGS := -mcpu=cortex-m3 -mthumb -T $(LDSCRIPT) -nostdlib -nostartfiles \
               -Wl,--gc-sections -Wl,-Map=$(LEAN_ELF).map -Wl,--build-id=none
IRQ_LDFLAGS := $(patsubst %$(LEAN_ELF).map,%$(IRQ_ELF).map,$(LEANLDFLAGS))

LEAN_OBJS := $(addprefix $(BUILD)/, lean_rt.o lean_shims.o device_main.o \
              startup.o Device_gen.o)
# firmware-irq: the NVIC demo. Device_gen.o because Irq imports the Device
# module (its generated initializer chains to Device's).
IRQ_OBJS  := $(addprefix $(BUILD)/, lean_rt.o lean_shims.o lean_irq.o \
              irq_main.o startup.o Device_gen.o Irq_gen.o)

.PHONY: lean lean-gen lean-run lean-test lean-debug lean-gdb \
        lean-irq lean-irq-run lean-irq-test

lean-gen:
	$(LAKE) build LeanBareMetalDevice LeanBareMetalIrq

lean: lean-gen $(LEAN_ELF)

lean-irq: lean-gen $(IRQ_ELF)

# Generated-C objects: Device_gen.o <- Device.c, Irq_gen.o <- Irq.c
$(BUILD)/%_gen.o: .lake/build/ir/LeanBareMetal/%.c | $(BUILD)
	$(CC) -mcpu=cortex-m3 -mthumb -Os -g3 -w -Isrc -I$(LEANTC)/include \
	      -ffunction-sections -fdata-sections -c $< -o $@

$(BUILD)/%.o: device/%.c | $(BUILD)
	$(CC) $(LEANCFLAGS) -c $< -o $@

$(LEAN_ELF): $(LEAN_OBJS) $(LDSCRIPT) | $(BUILD)
	$(CC) $(LEAN_OBJS) $(LEANLDFLAGS) -o $@
	$(SIZE) $@

$(IRQ_ELF): $(IRQ_OBJS) $(LDSCRIPT) | $(BUILD)
	$(CC) $(IRQ_OBJS) $(IRQ_LDFLAGS) -o $@
	$(SIZE) $@

lean-run: lean
	$(QEMU) -machine $(MACHINE) -nographic -semihosting -kernel $(LEAN_ELF)
	# parked after printing 42 -> leave console with Ctrl-A then x

# Terminal 1: `make lean-debug`  (QEMU frozen at reset with the LEAN image)
# Terminal 2: `make lean-gdb`    (same self-healing attach as `gdb`)
lean-debug: lean
	$(QEMU) -machine $(MACHINE) -nographic -semihosting -kernel $(LEAN_ELF) -S -s
	# paused on :$(GDBPORT) -- run `make lean-gdb` in another terminal

lean-gdb: lean
	@pidfile=build/qemu-lean-gdb.pid; \
	echo ">> QEMU console (Lean demo) streams to build/qemu-lean-console.log -- watch with: tail -f build/qemu-lean-console.log"; \
	waited=0; \
	while ! ss -ltn "( sport = :$(GDBPORT) )" | grep -q LISTEN; do \
		if [ $$waited -eq 0 ] && [ ! -f $$pidfile ]; then \
			echo ">> no gdbstub on :$(GDBPORT) -- starting QEMU (LEAN image, paused)"; \
			$(QEMU) -machine $(MACHINE) -nographic -semihosting -kernel $(LEAN_ELF) -S -s > build/qemu-lean-console.log 2>&1 & echo $$! > $$pidfile; \
		fi; \
		waited=$$((waited+1)); \
		if [ $$waited -gt 40 ]; then echo ">> FATAL: gdbstub never came up on :$(GDBPORT)"; \
			[ -f $$pidfile ] && kill $$(cat $$pidfile) 2>/dev/null && rm -f $$pidfile; exit 1; fi; \
		sleep 0.25; \
	done; \
	$(GDB) $(LEAN_ELF) -x gdb/gdbinit; rc=$$?; \
	if [ -f $$pidfile ]; then \
		kill $$(cat $$pidfile) 2>/dev/null; rm -f $$pidfile; \
		echo ">> closed the background QEMU it started"; \
	fi; \
	exit $$rc

lean-test:
	@$(MAKE) --no-print-directory BUILD=$(TESTBUILD) EXTRACFLAGS="$(TESTDEFS)" lean >/dev/null
	@out=$$($(QEMU) -machine $(MACHINE) -nographic -semihosting \
	         -kernel $(TESTBUILD)/firmware-lean.elf 2>&1); rc=$$?; \
	echo "$$out" | tr -d '\r'; \
	if [ $$rc -eq 0 ] && echo "$$out" | tr -d '\r' | grep -q '^42$$' \
	   && echo "$$out" | tr -d '\r' | grep -q '^055$$' \
	   && echo "$$out" | tr -d '\r' | grep -q '^RECYCLE ASSERT PASS$$'; then \
		echo "LEAN-ON-METAL TEST PASS"; \
	else \
		echo "LEAN-ON-METAL TEST FAIL (exit $$rc)"; exit 1; \
	fi

# ---------------------------------------------------------------------------
# NVIC demo on Lean: entry prints "init", parks the world token in a C cell,
# arms IRQ13 and software-pends it via STIR. The vector table routes the
# exception through the C trampoline into the Lean handler, which steals
# the world, prints "irq", gives the world back and RETURNS; main resumes,
# re-steals the world, prints "returned" and exits/parks.
# ---------------------------------------------------------------------------

lean-irq-run: lean-irq
	$(QEMU) -machine $(MACHINE) -nographic -semihosting -kernel $(IRQ_ELF)
	# parked after "returned" -> leave console with Ctrl-A then x

lean-irq-test:
	@$(MAKE) --no-print-directory BUILD=$(TESTBUILD) EXTRACFLAGS="$(TESTDEFS)" lean-irq >/dev/null
	@out=$$($(QEMU) -machine $(MACHINE) -nographic -semihosting \
	         -kernel $(TESTBUILD)/firmware-irq.elf 2>&1); rc=$$?; \
	echo "$$out" | tr -d '\r'; \
	if [ $$rc -eq 0 ] && echo "$$out" | tr -d '\r' | grep -q '^init$$' \
	   && echo "$$out" | tr -d '\r' | grep -q '^irq$$' \
	   && echo "$$out" | tr -d '\r' | grep -q '^returned$$'; then \
		echo "LEAN-IRQ TEST PASS"; \
	else \
		echo "LEAN-IRQ TEST FAIL (exit $$rc)"; exit 1; \
	fi
