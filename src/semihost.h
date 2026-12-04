#ifndef SEMIHOST_H
#define SEMIHOST_H

#include <stdint.h>

/*
 * ARMv7-M semihosting.
 *
 * A `bkpt 0xAB` trap hands control to the host debugger/emulator.
 * QEMU implements it when started with `-semihosting`. No peripheral
 * emulation is involved: it is a pure CPU exception handled by QEMU.
 *
 * Reference: ARM ADIv5.1, "Semihosting" chapter (HBAB-0511).
 */

#define SYS_OPEN                        0x01
#define SYS_CLOSE                       0x02
#define SYS_WRITEC                      0x03 /* r1 -> char               */
#define SYS_WRITE0                      0x04 /* r1 -> NUL-terminated str */
#define SYS_ISTREAM                     0x09
#define SYS_EXIT                        0x18 /* r1 -> {reason, code}     */

/* Angel software-priority reasons for SYS_EXIT */
#define ADP_Stopped_ApplicationExit     0x20026 /* normal application exit */

static inline long semihost_call(long op, const void *arg)
{
    register long r0 __asm__("r0") = op;
    register const void *r1 __asm__("r1") = arg;

    __asm__ volatile("bkpt 0xAB"
                     : "+r"(r0)
                     : "r"(r1)
                     : "memory");
    return r0;
}

static inline void semihost_putc(char c)
{
    (void)semihost_call(SYS_WRITEC, (const void *)&c);
}

static inline void semihost_puts(const char *s)
{
    (void)semihost_call(SYS_WRITE0, s);
}

static inline void semihost_exit(void)
{
    /* M-profile twist: SYS_EXIT receives the Angel halfword SWI reason
     * directly in r1, not a pointer to an A-profile {reason, code} block.
     * QEMU recognizes ADP_Stopped_ApplicationExit here and quits with 0. */
    (void)semihost_call(SYS_EXIT,
                        (const void *)(uintptr_t)ADP_Stopped_ApplicationExit);
    for (;;)
        ;
}

/*
 * How the program ends.
 *
 * Default (interactive/debug): park forever in a WFI loop. The emulator
 * survives program completion so gdb sessions keep working; think of it
 * as what real firmware does when it runs out of work.
 *
 * With -DFIRMWARE_SEMIHOST_EXIT (used by `make test` / `make lean-test`):
 * terminate QEMU with status 0 so headless automation gets an exit code.
 */
#ifdef FIRMWARE_SEMIHOST_EXIT
static inline void semihost_stop(void) { semihost_exit(); }
#else
static inline void semihost_stop(void)
{
    for (;;)
        __asm__ volatile("wfi");
}
#endif

#endif /* SEMIHOST_H */
