/*
 * device_main.c -- boot glue: called from Reset_Handler (src/startup.c).
 *
 * Runs the Lean-compiled program on the Cortex-M3. The Lean `entry`
 * exits the machine itself via the semihosting bridge, so main must not
 * return; if it somehow does, we trap.
 */

#include <lean/lean.h>
#include <stdint.h>

#include "semihost.h"

/* exported by Lean via @[export device_entry] */
uint8_t device_entry(uint8_t);

/* module initializer generated for LeanBareMetal.Device */
extern lean_object *initialize_lean__bare__metal_LeanBareMetal_Device(uint8_t builtin);

int main(void)
{
    (void)initialize_lean__bare__metal_LeanBareMetal_Device(1);

    uint8_t const rc = device_entry(0);

    semihost_puts("device_entry returned unexpectedly: code ");
    semihost_putc((char)('0' + (rc % 10u)));
    semihost_puts("\r\n");
    for (;;)
        ;
}
