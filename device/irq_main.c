/*
 * irq_main.c -- boot glue for the NVIC demo (firmware-irq.elf).
 * Counterpart of device_main.c for the LeanBareMetal.Irq module.
 */

#include <lean/lean.h>
#include <stdint.h>

#include "semihost.h"

/* exported by Lean via @[export lean_irq_entry] */
uint8_t lean_irq_entry(uint8_t);

/* module initializer generated for LeanBareMetal.Irq */
extern lean_object *initialize_lean__bare__metal_LeanBareMetal_Irq(uint8_t builtin);

int main(void)
{
    (void)initialize_lean__bare__metal_LeanBareMetal_Irq(1);

    uint8_t const rc = lean_irq_entry(0);

    /* Not reached on device: lean_irq_entry ends in semiExit (parks by
     * default, quits QEMU in the test build) after the ISR round trip. */
    semihost_puts("lean_irq_entry returned unexpectedly: code ");
    semihost_putc((char)('0' + (rc % 10u)));
    semihost_puts("\r\n");
    for (;;)
        ;
}
