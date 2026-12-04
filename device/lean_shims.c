/*
 * lean_shims.c -- extern bridges between Lean-generated C and semihosting.
 *
 * World-passing style: Lean threads the `World` token (a phantom UInt8,
 * unboxed by the extern convention) through every effectful call, so the
 * compiler can neither erase nor reorder them. The shim simply returns
 * the token unchanged -- its "content" is irrelevant, only the data
 * dependency it creates matters.
 *
 * Generated C contract (verified against Device.c):
 *   uint8_t lean_semi_world(uint8_t);             -- initial token factory
 *   uint8_t lean_semi_putc(uint8_t c, uint8_t w);
 *   uint8_t lean_semi_puts(lean_object* s, uint8_t w); -- in-place String
 *   uint8_t lean_semi_exit(uint8_t code, uint8_t w);
 *   uint8_t lean_rt_mark_baseline(uint8_t w);     -- allocator witness cfg
 *   uint8_t lean_rt_assert_recycled(uint8_t w);   -- recycle proof obligation
 */

#include <stdint.h>

#include <lean/lean.h>

#include "semihost.h"

/* Allocator conformance counters (defined in lean_rt.c). */
extern uint32_t g_allocs, g_frees, g_fresh;

/* Snapshot taken by the device program before the allocating demo. */
static uint32_t g_allocs_base, g_frees_base, g_fresh_base;

static void puts_u32(uint32_t v)   /* decimal, no libc */
{
    char buf[10];
    unsigned n = 0;
    do {
        buf[n++] = (char)('0' + v % 10u);
        v /= 10u;
    } while (v && n < sizeof buf);
    while (n)
        semihost_putc(buf[--n]);
}

/* C: `uint8_t lean_rt_mark_baseline(uint8_t)` -- record the counters before
 * the demo so the assertion measures the demo's own allocation traffic. */
uint8_t lean_rt_mark_baseline(uint8_t w)
{
    g_allocs_base = g_allocs;
    g_frees_base = g_frees;
    g_fresh_base = g_fresh;
    return w;
}

/* C: `uint8_t lean_rt_assert_recycled(uint8_t)` -- rung-0 runtime check of
 * the recycling allocator: the demo allocated at least its 10 cons nodes
 * and freed all but the persistent `nil` wrapper (the one-by-design leak).
 * Abort (nonzero semihost exit) on violation; print the witness on success. */
uint8_t lean_rt_assert_recycled(uint8_t w)
{
    uint32_t const allocs = g_allocs - g_allocs_base;
    uint32_t const frees = g_frees - g_frees_base;

    semihost_puts("allocs=");
    puts_u32(allocs);
    semihost_puts(" frees=");
    puts_u32(frees);
    semihost_puts(" fresh=");
    puts_u32(g_fresh - g_fresh_base);
    semihost_puts("\r\n");

    if (allocs < 10u || frees + 1u < allocs) {
        semihost_puts("RECYCLE ASSERT FAIL\r\n");
        semihost_exit();       /* test build: nonzero exit; park build: stop */
        return w;              /* not reached in test build */
    }
    semihost_puts("RECYCLE ASSERT PASS\r\n");
    return w;
}

/* Initial world token factory; content irrelevant, existence is all. */
uint8_t lean_semi_world(uint8_t unused)
{
    (void)unused;
    return 0;
}

uint8_t lean_semi_putc(uint8_t c, uint8_t w)
{
    semihost_putc((char)c);
    return w;
}

/* Print a Lean `String` in place. The object is the runtime's
 * lean_string_object: { header, size, capacity, length, data[] } where
 * `length` is the UTF-8 byte count and data is the payload. We walk it
 * directly -- no copy, no ByteArray conversion, nothing allocated --
 * so this is legal from the ISR (a literal sits in flash with m_rc = 0).
 * UTF-8 bytes go out raw; the terminal decodes them. */
uint8_t lean_semi_puts(lean_object *s, uint8_t w)
{
    lean_string_object *str = (lean_string_object *)s;
    for (size_t i = 0; i < str->m_length; i++)
        semihost_putc(str->m_data[i]);
    return w;
}

uint8_t lean_semi_exit(uint8_t code, uint8_t w)
{
    if (code != 0) {
        semihost_puts("lean device exited with code ");
        semihost_putc((char)('0' + (code % 10u)));
        semihost_puts("\r\n");
    }
#ifndef FIRMWARE_SEMIHOST_EXIT
    semihost_puts("lean: done -- parked (QEMU kept alive)\r\n");
#endif
    semihost_stop(); /* test build: quits QEMU; default: parks */
    return w;        /* not reached */
}
