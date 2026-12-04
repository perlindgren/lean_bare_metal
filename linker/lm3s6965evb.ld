/*
 * Linker script for TI Stellaris LM3S6965 (QEMU machine: lm3s6965evb).
 * Memory map matches QEMU's machine exactly:
 *   - 256K flash  at 0x0000_0000 (vector table must sit here)
 *   -  64K SRAM   at 0x2000_0000
 */

ENTRY(Reset_Handler)

MEMORY
{
    FLASH (rx)  : ORIGIN = 0x00000000, LENGTH = 256K
    RAM   (rwx) : ORIGIN = 0x20000000, LENGTH = 64K
}

_estack = ORIGIN(RAM) + LENGTH(RAM);   /* initial MSP: top of SRAM */

SECTIONS
{
    .isr_vector : {
        KEEP(*(.isr_vector))
    } > FLASH

    .text : {
        . = ALIGN(4);
        *(.text) *(.text*)
        *(.rodata) *(.rodata*)
        *(.glue_7) *(.glue_7t)
        *(.arm.exidx) *(.arm.exidx*)
        . = ALIGN(4);
        _etext = .;
    } > FLASH

    /* LMA of .data: initial values stored in flash, copied to RAM at boot */
    _sidata = LOADADDR(.data);

    .data : {
        . = ALIGN(4);
        _sdata = .;
        *(.data) *(.data*)
        . = ALIGN(4);
        _edata = .;
    } > RAM AT > FLASH

    .bss (NOLOAD) : {
        . = ALIGN(4);
        _sbss = .;
        *(.bss) *(.bss*)
        *(COMMON)
        . = ALIGN(4);
        _ebss = .;
    } > RAM

    /* Fail the link if the stack has no room left in RAM */
    ASSERT(. < ORIGIN(RAM) + LENGTH(RAM) - 256, "RAM exhausted: no stack space left")

    /DISCARD/ : {
        *(.comment) *(.note*) *(.eh_frame*) *(.ARM.attributes)
    }
}
