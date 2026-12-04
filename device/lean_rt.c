/*
 * lean_rt.c -- minimal Lean 4 runtime for bare-metal Cortex-M3.
 *
 * Implements exactly the symbols the generated `Device.c` needs (verified
 * against lean.h v4.34.1 prototypes -- including lean.h makes any drift a
 * compile error). Design choices, in the name of a tiny trustworthy core:
 *
 *  - Allocation: a recycling allocator that CONFORMS TO THE PROVEN SPEC in
 *    `LeanBareMetal/Rt/Alloc.lean` (rung 1): per-size-class regions, each a
 *    grid of `cnt` blocks of size `sz` starting at `base` (base = previous
 *    region end, first base 0 => regions tile [0, 288) with no overlap, per
 *    `demo_disjoint`), a bump counter for fresh blocks (`alloc_lifo`'s
 *    fresh case), and a LIFO free list per class reusing the just-freed
 *    block first (`alloc_lifo`). Blocks are only ever `blockAt cl k`
 *    addresses (`in_region`); total capacity makes OOM unreachable for the
 *    demo workload (`totality` -- here it is a trap, not a crash).
 *    Allocation sizes outside the two demo classes are a trap: the spec has
 *    no region for them, so a silent fallback would break the guarantee.
 *  - Release protocol (the spec's `release`): `lean_dec_ref_cold` recurses
 *    through ctor fields and pushes the freed block -- LIFO, as the spec
 *    requires. Non-ctor heap objects (strings, arrays, ...) are a trap.
 *    Objects marked persistent (`lean_mark_persistent` => rc stays 0, the
 *    lean.h convention) are never freed; that is how the interned `nil`
 *    survives -- a deliberate one-block leak the test tolerates.
 *  - Bignum paths (lean_nat_big_*, lean_big_usize_to_nat) are dead code in
 *    Device.lean -- all values are small scalars -- but must link. They
 *    trap loudly instead of being silently wrong.
 *  - initialize_Init: our device program never executes compiled `Init`
 *    code at runtime; the generated init chain only needs *a* symbol.
 */

#include <lean/lean.h>

#include "semihost.h"

/* ------------------------------------------------------------------ alloc */

/* Regions mirror `demoSpec = [(8,4),(16,16)]` from the spec: region i is a
 * grid of `cnt` blocks of `sz` bytes at spec-offset `off` (`off` = running
 * capacity prefix, demoCap = 288). Keep in sync with LeanBareMetal.Rt.Alloc!
 * The spec's abstract addresses 0..288 become REAL pointers by adding the
 * pool's link address (`g_pool` lands wherever the linker likes -- verified
 * at 0x20000028, NOT 0 -- so `pool_base` is computed, not assumed). */
typedef struct {
    uint32_t off;       /* region start in spec space (demoSpec prefix)  */
    uint32_t cnt;       /* number of blocks                              */
    uint32_t sz;        /* block size == the routing key (bytes)         */
    uint32_t bump;      /* blocks carved so far == spec's `m`            */
    void *free_head;    /* LIFO of released blocks (payload holds the
                         * next pointer; payload size >= sz >= 8 words)  */
} region_t;

static region_t g_regions[2] = {
    { .off = 0,  .cnt = 4,  .sz = 8  },  /* class 0: wrappers/boxables   */
    { .off = 32, .cnt = 16, .sz = 16 },  /* class 1: cons nodes & pairs  */
};

#define NREG (sizeof(g_regions) / sizeof(g_regions[0]))

uint32_t g_allocs, g_frees, g_fresh;      /* spec-conformance witnesses */
uint32_t g_allocs_cls[NREG], g_fresh_cls[NREG];

/* The pool: static storage standing in for the spec's abstract block grid;
 * 8-aligned as mi_malloc_small guarantees. */
static __attribute__((aligned(8))) unsigned char g_pool[288];

static uintptr_t pool_base;           /* g_pool's link address, lazy-set */

LEAN_NORETURN static void rt_abort(const char *why);
static void rt_puts(const char *s);

static void rt_put_hex(uint32_t v)
{
    static const char digs[] = "0123456789abcdef";
    for (int i = 28; i >= 0; i -= 4)
        semihost_putc(digs[(v >> i) & 0xfu]);
}

static uintptr_t rt_pool_base(void)
{
    if (!pool_base)
        pool_base = (uintptr_t)g_pool;
    return pool_base;
}

static region_t *region_for_size(size_t size)
{
    for (unsigned i = 0; i < NREG; i++)
        if (g_regions[i].sz == size)
            return &g_regions[i];
    return 0;
}

/* In which region does this heap pointer live? (spec `in_region`) */
static region_t *region_for_ptr(void *p)
{
    uintptr_t const b = rt_pool_base();
    for (unsigned i = 0; i < NREG; i++) {
        uintptr_t const lo = b + g_regions[i].off;
        uintptr_t const hi = lo + g_regions[i].sz * (uintptr_t)g_regions[i].cnt;
        if ((uintptr_t)p >= lo && (uintptr_t)p < hi)
            return &g_regions[i];
    }
    return 0;
}

void * mi_malloc_small(size_t size)
{
    region_t *const r = region_for_size(size);
    if (!r)
        rt_abort("alloc: size outside demo size classes (spec has no region)");

    unsigned const cls = (unsigned)(r - g_regions);
    g_allocs++;
    g_allocs_cls[cls]++;

    /* LIFO reuse first: spec `alloc` pops `free` when nonempty. */
    if (r->free_head) {
        void *const p = r->free_head;
        r->free_head = *(void **)p;
        return p;
    }

    /* Fresh block: bump, inductively yields exactly `blockAt cl k`
     * (bump == 0 starts at the region base thanks to .bss zero-init). */
    if (r->bump >= r->cnt)
        rt_abort("alloc: region exhausted (spec totality: cannot happen)");
    g_fresh++;
    g_fresh_cls[cls]++;
    void *const p = (void *)(rt_pool_base() + r->off + r->bump++ * r->sz);
#ifdef RT_TRACE
    rt_puts("A sz=");
    rt_put_hex((uint32_t)size);
    rt_puts(" -> ");
    rt_put_hex((uint32_t)(uintptr_t)p);
    rt_puts("\r\n");
#endif
    return p;
}

void * mi_malloc(size_t size) { return mi_malloc_small(size); }

/* ---------------------------------------------------------------- release */

static void push_free(region_t *r, void *p)
{
#ifdef RT_TRACE
    rt_puts("P cls=");
    rt_put_hex((uint32_t)(r - g_regions));
    rt_puts(" blk=");
    rt_put_hex((uint32_t)(uintptr_t)p);
    rt_puts(" tag=");
    rt_put_hex(((lean_object *)p)->m_tag);
    rt_puts(" nobj=");
    rt_put_hex(((lean_object *)p)->m_other);
    rt_puts("\r\n");
#endif
    /* LIFO link FIRST: the block's first word becomes the next pointer.
     * (Without this the pop below walks stale field data -- the freed
     * block's old payload is NOT a free link.) */
    *(void **)p = r->free_head;
    r->free_head = p;   /* spec `release`: freed block becomes the head */
}

/* Release protocol of the spec: block currently live, recurse into fields,
 * return to its class' free list. Traps mark the protocol's out-of-scope
 * cases (rung 4 territory), never silent misbehavior. */
void lean_dec_ref_cold(lean_object *o)
{
    if (lean_is_scalar(o))
        return;                      /* scalars have no block to recycle */
    if (o->m_rc != 1)
        rt_abort("free: dec_ref_cold must see the last owner (rc == 1)");
    if (!lean_is_ctor(o))
        rt_abort("free: non-ctor heap object (strings/arrays out of spec)");

    /* `region_for_ptr` IS the spec's `in_region` obligation. (`m_cs_sz` is
     * deliberately NOT consulted: lean.h stamps it with the pool-RELATIVE
     * address, which closed terms bake as pointers -- pool base 0 is the
     * only self-consistent choice, and block identity here is the address
     * itself.) */
    region_t *const r = region_for_ptr(o);
    if (!r) {
        rt_puts("free(cold): bad block 0x");
        rt_put_hex((uint32_t)(uintptr_t)o);
        rt_abort(" outside demo regions (spec in_region broken)");
    }

    for (size_t i = 0, n = lean_ctor_num_objs(o); i < n; i++)
        lean_dec_ref(lean_ctor_get(o, i));

    g_frees++;
    push_free(r, o);
}

/* Persistent objects keep rc == 0 forever (lean.h convention); the interned
 * `nil` is the device's one permanent block. */
void lean_mark_persistent(lean_object *o)
{
    if (!lean_is_scalar(o))
        o->m_rc = 0;
}

/* lean.h's exclusive fast path (`lean_dec_ref_known`: rc == 1) drops the
 * fields itself and hands us the corpse -- release WITHOUT field recursion
 * (recursing again would double-free). Same destination as the spec's
 * `release`: the block joins its class' LIFO free list. */
void lean_free_object(lean_object *o)
{
    if (lean_is_scalar(o))
        return;

    region_t *const r = region_for_ptr(o);
    if (!r) {
        rt_puts("free(fast): bad block 0x");
        rt_put_hex((uint32_t)(uintptr_t)o);
        rt_abort(" outside demo regions (spec in_region broken)");
    }

    g_frees++;
#ifdef RT_TRACE
    rt_puts("f ");
    rt_put_hex((uint32_t)(uintptr_t)o);
    rt_puts("\r\n");
#endif
    push_free(r, o);
}

/* Big-object allocation (huge ctors/arrays): outside every demo region --
 * the device workload never reaches it; the linker just needs the symbol. */
lean_object *lean_alloc_object(size_t sz)
{
    (void)sz;
    rt_abort("alloc_object: big objects are outside the demo spec");
}

/* ------------------------------------------------------------ heartbeat   */

/* Fuel counter for the elaborator's timeout; meaningless on a MCU loop. */
void lean_inc_heartbeat(void) {}

/* ------------------------------------------------------------ diagnostics */

static void rt_puts(const char *s) { semihost_puts(s); }

LEAN_NORETURN static void rt_abort(const char *why)
{
    rt_puts("lean-rt FATAL: ");
    rt_puts(why);
    rt_puts("\r\n");
    semihost_exit();
    for (;;)
        ; /* semihost_exit loops internally; keep gcc's noreturn happy */
}

LEAN_NORETURN void lean_internal_panic_out_of_memory(void)
{
    rt_abort("out of memory (lean pool exhausted)");
}

/* ----------------------------------------------------------- lazy globals */

/* lean.h declares: lean_object * lean_initialize_runtime_module(void);
 * The real one bootstraps small interned objects; we need none. */
lean_object *lean_initialize_runtime_module(void)
{
    return lean_box(0);
}

/* obj_once: cold path of the lazy-global fast path in lean.h
 * (fast path checks tok->state == 1; we are single-threaded). */
lean_object *lean_obj_once_cold(lean_object **loc, lean_once_cell_t *tok,
                                lean_object *(*init)(void))
{
    if (tok->state != 1) {
        *loc = init();
        tok->state = 1;
    }
    return *loc;
}

uint8_t lean_uint8_once_cold(uint8_t *loc, lean_once_cell_t *tok,
                             uint8_t (*init)(void))
{
    if (tok->state != 1) {
        *loc = init();
        tok->state = 1;
    }
    return *loc;
}

uint32_t lean_uint32_once_cold(uint32_t *loc, lean_once_cell_t *tok,
                               uint32_t (*init)(void))
{
    if (tok->state != 1) {
        *loc = init();
        tok->state = 1;
    }
    return *loc;
}

/* ------------------------------------------------------------- assertions */

/* lean.h redefines `assert` to call this (and uses it in lean_ctor_get etc.
 * even under -DNDEBUG -- the linker found the references). Reported, then
 * QEMU exits nonzero: an assertion trip is a failed test, not a shrug. */
void lean_notify_assert(const char *file, int line, const char *cond)
{
    char line_buf[12];
    unsigned n = 0;
    unsigned v = (unsigned)(line < 0 ? 0 : line);
    do {
        line_buf[n++] = (char)('0' + v % 10u);
        v /= 10u;
    } while (v && n < sizeof line_buf);

    rt_puts("lean-rt ASSERT: ");
    rt_puts(cond);
    rt_puts(" at ");
    rt_puts(file);
    rt_puts(":");
    while (n)
        semihost_putc(line_buf[--n]);
    rt_puts("\r\n");
    semihost_exit();
    for (;;)
        ;
}

/* ---------------------------------------------------- dead bignum paths */

/* Which symbol tripped? __func__ from the calling wrapper says so. */
#define rt_bignum_trap() rt_bignum_trap_(__func__)

static LEAN_NORETURN void rt_bignum_trap_(const char *who)
{
    rt_puts("bignum path reached on device: ");
    rt_puts(who);
    rt_abort(" (should be dead code)");
}

lean_object *lean_nat_big_add(lean_object *a, lean_object *b)
{
    (void)a; (void)b; rt_bignum_trap();
}

lean_object *lean_nat_big_sub(lean_object *a, lean_object *b)
{
    (void)a; (void)b; rt_bignum_trap();
}

lean_object *lean_nat_big_div(lean_object *a, lean_object *b)
{
    (void)a; (void)b; rt_bignum_trap();
}

lean_object *lean_nat_big_mod(lean_object *a, lean_object *b)
{
    (void)a; (void)b; rt_bignum_trap();
}

uint8_t lean_uint8_of_big_nat(lean_object *a)
{
    (void)a; rt_bignum_trap();
}

bool lean_nat_big_eq(lean_object *a, lean_object *b)
{
    (void)a; (void)b; rt_bignum_trap();
}

lean_obj_res lean_big_usize_to_nat(size_t n)
{
    (void)n; rt_bignum_trap();
}

/* ------------------------------------------------------- module registry */

/* Compiled `Init` code is not linked for the device; the generated init
 * chain only needs the symbol to exist. */
lean_object *initialize_Init(uint8_t builtin)
{
    (void)builtin;
    return lean_box(0);
}
