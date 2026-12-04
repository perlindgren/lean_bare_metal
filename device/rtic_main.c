/*
 * rtic_main.c -- boot glue for the RTIC demo (firmware-rtic.elf).
 *
 * This is the RTIC runtime's `main` in miniature, and it is three lines
 * of choreography because the analysis did all the work:
 *
 *   1. init runs ALONE: it prints, fills the pool, arms the IRQs -- and
 *      ends by depositing the live world token in the cell (the RTIC
 *      "return the resources / enable preemption" step, world edition).
 *   2. Fire task1 (the external event; a bare C pend, no world needed --
 *      world-passing is a Lean-side discipline, not a C one). The task
 *      ladder runs entirely in handler mode via NVIC nesting.
 *   3. Idle: swap the cell -- whatever token the timeline last produced
 *      becomes idle's world. RTIC's idle is `loop {}`; ours ends in
 *      semiExit so the test build can PASS (park build parks).
 */

#include <lean/lean.h>
#include <stdint.h>

#include "semihost.h"

#define NVIC_ISPR0 (*(volatile uint32_t *)0xE000E200u)

/* exported by Lean (LeanBareMetal/Rtic.lean) via @[export] */
uint8_t lean_rtic_init(uint8_t);
uint8_t lean_rtic_idle(uint8_t);
uint8_t lean_world_swap(uint8_t);

/* module initializer generated for LeanBareMetal.Rtic */
extern lean_object *initialize_lean__bare__metal_LeanBareMetal_Rtic(uint8_t builtin);

int main(void)
{
    (void)initialize_lean__bare__metal_LeanBareMetal_Rtic(1);

    (void)lean_rtic_init(1);                        /* init: alone, fills pool, arms, deposits world */
    NVIC_ISPR0 = 1u << 13;                          /* fire task1 (hardware event, bare C) */
    __asm volatile("dsb; isb");

    uint8_t const w = lean_world_swap(0);           /* scheduler hands idle the live world */
    (void)lean_rtic_idle(w);

    /* Not reached: idleBody ends in semiExit (park / test-exit). */
    semihost_puts("lean_rtic_idle returned unexpectedly\r\n");
    for (;;)
        ;
}
