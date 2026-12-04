/*
 * Hello world, bare-metal on Cortex-M3 (QEMU machine: lm3s6965evb).
 *
 * No drivers, no peripheral registers: the output is a semihosting
 * trap (bkpt 0xAB) that QEMU services directly. Program exit is
 * likewise a semihosting request, so QEMU quits with our exit code.
 */

#include "semihost.h"

volatile int guard;  /* a variable to poke at from gdb */
volatile int result; /* some_function's return value, readable in gdb */

int some_function(void) /* a function to break at with gdb */
{
    return 123;
}

int main(void)
{
    guard = 42;
    semihost_puts("hello, world from Cortex-M3 @ lm3s6965evb\r\n");
    result = some_function();
    return 0; /* Reset_Handler converts this to SYS_EXIT -> QEMU quits */
}


