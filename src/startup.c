#include <stdint.h>

#include "semihost.h"

/* Provided by linker/lm3s6965evb.ld */
extern uint32_t _estack;  /* top of stack                    */
extern uint32_t _sidata;  /* load address (flash) of .data   */
extern uint32_t _sdata;   /* start of .data in RAM           */
extern uint32_t _edata;   /* end   of .data in RAM           */
extern uint32_t _sbss;    /* start of .bss                   */
extern uint32_t _ebss;    /* end   of .bss                   */

int main(void);
void Reset_Handler(void);
void Default_Handler(void);

void Default_Handler(void)
{
    /* Any unexpected exception parks here; inspect via gdb. */
    for (;;)
        ;
}

/* Vector slot for IRQ13. The irq firmware overrides this weak stub with
 * the real trampoline (device/lean_irq.c) that calls into Lean; the other
 * firmwares keep the park default and never enable the IRQ anyway. */
__attribute__((weak)) void lean_irq13_isr(void)
{
    Default_Handler();
}

/* Vector slot for IRQ14, same weak-default pattern: only the RTIC demo
 * (device/lean_rtic.c) binds it -- as task2's trampoline. */
__attribute__((weak)) void lean_irq14_isr(void)
{
    Default_Handler();
}

void Reset_Handler(void)
{
    uint32_t *src, *dst;

    /* .data: initialized globals live in flash, copy to RAM */
    for (src = &_sidata, dst = &_sdata; dst < &_edata;)
        *dst++ = *src++;

    /* .bss: zero-initialized globals */
    for (dst = &_sbss; dst < &_ebss;)
        *dst++ = 0;

    /* Cortex-M enables interrupts unconditionally out of reset;
     * nothing is unmasked since no NVIC IRQs are used here. */

    int rc = main();
    (void)rc; /* no exit-code channel via QEMU; see semihost_stop() */
    semihost_stop();
}

#define IRQ_DEFAULT Default_Handler

/* Vector table: placed at 0x0000_0000 (flash), fetched by the
 * core on reset: [0] = initial MSP, [1] = reset vector. */
__attribute__((used, section(".isr_vector")))
void (*const vectors[])(void) = {
    (void (*)(void))&_estack, /*  0: initial stack pointer       */
    Reset_Handler,            /*  1: reset                       */
    Default_Handler,          /*  2: NMI                         */
    Default_Handler,          /*  3: HardFault                   */
    Default_Handler,          /*  4: MemManage                   */
    Default_Handler,          /*  5: BusFault                    */
    Default_Handler,          /*  6: UsageFault                  */
    Default_Handler,          /*  7: reserved                    */
    Default_Handler,          /*  8: reserved                    */
    Default_Handler,          /*  9: reserved                    */
    Default_Handler,          /* 10: reserved                    */
    Default_Handler,          /* 11: SVCall                      */
    Default_Handler,          /* 12: DebugMon                    */
    Default_Handler,          /* 13: reserved                    */
    Default_Handler,          /* 14: PendSV                      */
    Default_Handler,          /* 15: SysTick                     */
    /* LM3S6965 external interrupts, IRQ0..IRQ34 */
    IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT,     /*  0- 4 */
    IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT,     /*  5- 9 */
    IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT, lean_irq13_isr, lean_irq14_isr, /* 10-14 */
    IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT,
    IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT,
    IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT,
    IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT, IRQ_DEFAULT,
};
