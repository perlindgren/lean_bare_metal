/-
  LeanBareMetal.Rt.Alloc -- formal specification of the device allocator
  (rung 1 of the verify-the-artifact plan).

  What this specifies
  -------------------
  The BLOCK SERVICE: `alloc`/`release` over a bounded pool of size classes.
  The data definitions below are the shapes the C runtime (`device/lean_rt.c`)
  mirrors directly: a per-class bump counter `m` and one LIFO free list per
  class, threaded through freed blocks. Every constant in that C file (class
  sizes, block counts, region bases) must cite a definition here.

  What this does NOT specify (later rungs)
  ----------------------------------------
  * that abstract `Addr`s are those RAM words, or that the C free-list
    threading implements this LIFO exactly -- rung 2 (bit-precise mirror +
    differential testing), rung 4 (IR/C semantics).
  * WHO may call `release` -- i.e. that the generated `lean_dec` calls make
    release fire exactly once per dead object. That is the codegen's
    ownership analysis; the traced layer below takes protocol-conforming
    traces as GIVEN. Today the runtime `recycle:` assertion shadows it
    empirically.

  The sized-types promise
  -----------------------
  The program's shapes are bounded at build time, so `classes`/`counts` are
  compile-time data. `totality` then says: if each class's live count stays
  under its `cnt`, `alloc` NEVER fails -- out-of-memory is unreachable.

  The partition invariant uses `List.Perm` + `List.Nodup` (4.34.1 core has
  no `Multiset`). Perm lemmas are called fully qualified because their
  notation and names live inside the `List` namespace.
-/

namespace LeanBareMetal.Rt

abbrev Addr := Nat

/-! ## One size class -/

/-- A size class: block size `sz`, capacity `cnt` blocks, first block at
    `base`. Positivity `0 < sz` is carried as a hypothesis where needed. -/
structure Class where
  base : Addr
  sz   : Nat
  cnt  : Nat

/-- State of one class: `m` blocks carved out of the region, and the LIFO
    of addresses handed back by `release`. -/
structure ClState where
  m    : Nat
  free : List Addr

/-- Address of the `k`-th block of class `cl`. -/
def blockAt (cl : Class) (k : Nat) : Addr :=
  cl.base + k * cl.sz

/-- Next address `alloc` would carve (the C bump counter of this class). -/
def carve (cl : Class) (s : ClState) : Addr :=
  cl.base + s.m * cl.sz

/-- The block service, per class. `none` = class exhausted (ruled out
    per-class by `totality`). Reuse is strictly LIFO -- not politeness:
    it pins the address sequence so the C mirror can be compared lockstep. -/
def alloc (cl : Class) (s : ClState) : Option (Addr × ClState) :=
  match s.free with
  | a :: as => some (a, { s with free := as })
  | [] =>
      if s.m < cl.cnt
      then some (carve cl s, { s with m := s.m + 1 })
      else none

/-- The release step of `lean_dec_ref_cold` (after its recursive field
    decrements). Protocol obligation -- only the current owner, once --
    lives in the traced layer. -/
def release (_cl : Class) (s : ClState) (a : Addr) : ClState :=
  { s with free := a :: s.free }

/-- One class state in isolation: within capacity; every free-list entry is
    a carved block of this class. `reducible` so proofs can destructure it. -/
@[reducible]
def ClWF (cl : Class) (s : ClState) : Prop :=
  s.m ≤ cl.cnt ∧
  ∀ a ∈ s.free, ∃ k < s.m, a = blockAt cl k

/-- Traced invariant. `live` = blocks currently held by callers (the trace).
    Exact partition: every carved block is on the free list or live, never
    both, never neither -- a nodup permutation of the carved prefix. -/
@[reducible]
def ClTInv (cl : Class) (s : ClState) (live : List Addr) : Prop :=
  ClWF cl s ∧
  List.Nodup (s.free ++ live) ∧
  List.Perm (s.free ++ live) ((List.range s.m).map (blockAt cl))

/-! ### Helpers -/

private theorem exists_split {α : Type} {a : α} {l : List α} (h : a ∈ l) :
    ∃ l₁ l₂, l = l₁ ++ a :: l₂ := by
  induction l with
  | nil => cases h
  | cons x xs ih =>
      rcases List.eq_or_mem_of_mem_cons h with rfl | hx
      · exact ⟨[], xs, rfl⟩
      · obtain ⟨l₁, l₂, rfl⟩ := ih hx
        exact ⟨x :: l₁, l₂, rfl⟩

theorem blockAt_inj {cl : Class} (hsz : 0 < cl.sz) :
    Function.Injective (blockAt cl) := fun _ _ heq =>
  Nat.eq_of_mul_eq_mul_right hsz (Nat.add_left_cancel heq)

private theorem blockAt_strict {cl : Class} (_hsz : 0 < cl.sz) {k j : Nat}
    (h : k < j) : blockAt cl k + cl.sz ≤ blockAt cl j := by
  obtain ⟨d, rfl⟩ : ∃ d, j = k + d := ⟨j - k, by omega⟩
  have h1 : cl.sz ≤ d * cl.sz :=
    Nat.le_mul_of_pos_left cl.sz (by omega : 0 < d)
  show cl.base + k * cl.sz + cl.sz ≤ cl.base + (k + d) * cl.sz
  rw [Nat.add_mul, Nat.add_assoc]
  exact Nat.add_le_add_left (Nat.add_le_add_left h1 (k * cl.sz)) cl.base

/-- A nodup append cannot hide the suffix head inside the dropped prefix. -/
theorem nin_of_nodup_suffix {l₁ : List Addr} {a : Addr} {l₂ : List Addr}
    (h : (l₁ ++ a :: l₂).Nodup) : a ∉ l₁ := by
  induction l₁ with
  | nil => intro hx; cases hx
  | cons x xs ih =>
      intro hx
      have h' := List.pairwise_cons.mp h
      rw [List.mem_cons] at hx
      rcases hx with hxa | hxt
      · exact (h'.1 a (List.mem_append.mpr (Or.inr (List.Mem.head _)))) hxa.symm
      · exact ih h'.2 hxt

/-- Nodup survives taking a suffix. -/
theorem nodup_append_right {l m : List Addr} (h : (l ++ m).Nodup) : m.Nodup := by
  induction l with
  | nil => exact h
  | cons x xs ih =>
      have h' := List.pairwise_cons.mp h
      exact ih h'.2

/-- Every live block is a carved block: `x ∈ live` puts it at some
    `blockAt k` with `k < m`. -/
theorem live_is_carved {cl : Class} {s live x}
    (h : ClTInv cl s live) (_hsz : 0 < cl.sz) (hx : x ∈ live) :
    ∃ k < s.m, x = blockAt cl k := by
  obtain ⟨_, _, hperm⟩ := h
  have hmem : x ∈ s.free ++ live := List.mem_append.mpr (Or.inr hx)
  rw [hperm.mem_iff] at hmem
  rw [List.mem_map] at hmem
  obtain ⟨k, hk, rfl⟩ := hmem
  exact ⟨k, List.mem_range.mp hk, rfl⟩

/-! ## The theorem suite -/

/-- **LIFO reuse** (determinism): `alloc` pops the class head. The C mirror
    must return exactly this address sequence. -/
theorem alloc_lifo (cl : Class) (s : ClState) (a : Addr) (as : List Addr)
    (hfree : s.free = a :: as) :
    alloc cl s = some (a, { s with free := as }) := by
  simp only [alloc, hfree]

/-- `Nodup` is the abbreviation `Pairwise (· ≠ ·)`; simp sees through it in
    one direction only, so keep an explicit bridge. -/
theorem nodup_pairwise {l : List Addr} : List.Nodup l → @List.Pairwise Addr (· ≠ ·) l := id

/-- **Preservation + freshness + bounds.** If `alloc` hands out `a`:
    the traced invariant holds with `a` now live; `a` was not live; and `a`
    is a block of this class inside capacity. -/
theorem alloc_inv {cl : Class} (hsz : 0 < cl.sz) {s live a s'}
    (h : ClTInv cl s live) (hr : alloc cl s = some (a, s')) :
    ClTInv cl s' (a :: live) ∧ a ∉ live ∧ ∃ k < cl.cnt, a = blockAt cl k := by
  obtain ⟨⟨hcnt, hcars⟩, hnd, hperm⟩ := h
  -- classify the result, keeping `s.free = …` as a plain equation
  have hcase :
      (∃ x xs, s.free = x :: xs ∧ a = x ∧ s' = { s with free := xs }) ∨
      (s.free = [] ∧ s.m < cl.cnt ∧ a = carve cl s ∧
        s' = { s with m := s.m + 1 }) := by
    have hsplit : s.free = [] ∨ ∃ x xs, s.free = x :: xs := by
      cases s.free with
      | nil => exact Or.inl rfl
      | cons x xs => exact Or.inr ⟨x, xs, rfl⟩
    rcases hsplit with hfl | ⟨x, xs, hfl⟩
    · -- bump branch of `alloc`
      simp only [alloc, hfl] at hr
      rcases Nat.lt_or_ge s.m cl.cnt with hlt | hge
      · rw [ite_eq_left hlt] at hr
        obtain ⟨ha', hs'⟩ := Prod.mk.inj (Option.some.inj hr)
        rw [← hfl] at hs'
        exact Or.inr ⟨hfl, hlt, ha'.symm, hs'.symm⟩
      · rw [ite_eq_right (Nat.not_lt.mpr hge)] at hr
        cases hr
    · -- pop branch of `alloc`
      simp only [alloc, hfl] at hr
      obtain ⟨hax, hs'⟩ := Prod.mk.inj (Option.some.inj hr)
      exact Or.inl ⟨x, xs, hfl, hax.symm, hs'.symm⟩
  rcases hcase with ⟨x, xs, hfree, hax, hs'⟩ | ⟨hfree, hlt, ha, hs'⟩
  · -- reuse (pop) case
    subst hax
    rw [hfree] at hnd hperm hcars
    rw [hs']
    simp only [ClTInv, ClWF]
    rw [List.cons_append] at hnd hperm
    have p1 := List.perm_middle (a := a) (l₁ := xs) (l₂ := live)
    have hnd' := List.pairwise_cons.mp hnd
    refine ⟨⟨⟨hcnt, ?_⟩, p1.symm.nodup hnd, p1.trans hperm⟩,
      fun hxl => (hnd'.1 a (List.mem_append.mpr (Or.inr hxl))) rfl,
      ?_⟩
    · intro y hy
      obtain ⟨k, hk, heq⟩ := hcars y (List.mem_cons_of_mem a hy)
      exact ⟨k, hk, heq⟩
    · obtain ⟨k, hk, heq⟩ := hcars a (List.Mem.head _)
      exact ⟨k, Nat.lt_of_lt_of_le hk hcnt, heq⟩
  · -- fresh (bump) case
    subst ha
    rw [hfree] at hnd hperm hcars
    rw [hs']
    rw [List.nil_append] at hnd hperm
    simp only [ClTInv, ClWF]
    rw [hfree, List.nil_append]
    have pmap : ((List.range (s.m + 1)).map (blockAt cl)) =
        ((List.range s.m).map (blockAt cl)) ++ [carve cl s] := by
      rw [List.range_succ, List.map_append, List.map_singleton]
      simp only [carve, blockAt]
    have step : List.Perm (carve cl s :: (List.range s.m).map (blockAt cl))
        (((List.range s.m).map (blockAt cl)) ++ [carve cl s]) := by
      simpa only [List.append_nil] using
        (List.perm_middle (a := carve cl s)
          (l₁ := (List.range s.m).map (blockAt cl)) (l₂ := [])).symm
    have psum : List.Perm (carve cl s :: live)
        (((List.range s.m).map (blockAt cl)) ++ [carve cl s]) :=
      List.Perm.trans (List.Perm.cons _ hperm) step
    have hfresh : carve cl s ∉ live := by
      intro hxl
      rw [hperm.mem_iff, List.mem_map] at hxl
      obtain ⟨k, hk, heq⟩ := hxl
      have hk' : k < s.m := List.mem_range.mp hk
      have : k = s.m :=
        Nat.eq_of_mul_eq_mul_right hsz (Nat.add_left_cancel heq)
      omega
    refine ⟨⟨⟨Nat.succ_le_of_lt hlt, fun y hy => by nomatch hy⟩,
        List.pairwise_cons.mpr
          ⟨fun z hz heq => hfresh (heq ▸ hz), nodup_pairwise hnd⟩,
        (by rw [pmap]; simpa using psum)⟩,
      hfresh,
      ⟨s.m, hlt, rfl⟩⟩

/-- **Release preservation.** A conforming release (block currently live)
    restores the partition with `a` moved live → free. -/
theorem release_inv {cl : Class} (_hsz : 0 < cl.sz) {s live a}
    (h : ClTInv cl s live) (ha : a ∈ live) :
    ClTInv cl (release cl s a) (live.erase a) := by
  obtain ⟨⟨hcnt, hcars⟩, hnd, hperm⟩ := h
  obtain ⟨l₁, l₂, rfl⟩ := exists_split ha
  -- `a ∉ l₁`: it is the head of the nodup suffix `l₁ ++ a :: l₂`
  have hnl1 : a ∉ l₁ :=
    nin_of_nodup_suffix (nodup_append_right (m := l₁ ++ a :: l₂) hnd)
  have her : (l₁ ++ a :: l₂).erase a = l₁ ++ l₂ := by
    rw [List.erase_append]; simp [hnl1]
  rw [her]
  -- association-normalized hypotheses for the transport below
  have hnd2 : ((s.free ++ l₁) ++ a :: l₂).Nodup := by
    rw [List.append_assoc]; exact hnd
  have hperm2 : ((s.free ++ l₁) ++ a :: l₂).Perm
      ((List.range s.m).map (blockAt cl)) := by
    rw [List.append_assoc]; exact hperm
  -- permutation moving `a` from behind the free list to the front
  have assocP : List.Perm (a :: ((s.free ++ l₁) ++ l₂))
      (a :: (s.free ++ (l₁ ++ l₂))) := by
    rw [List.append_assoc]
  have p : List.Perm (a :: (s.free ++ (l₁ ++ l₂)))
      ((s.free ++ l₁) ++ a :: l₂) :=
    assocP.symm.trans ((List.perm_middle (l₁ := s.free ++ l₁) (l₂ := l₂)).symm)
  refine ⟨⟨hcnt, ?_⟩, p.symm.nodup hnd2, p.trans hperm2⟩
  · intro y hy
    have hy2 : y ∈ a :: s.free := hy
    rw [List.mem_cons] at hy2
    rcases hy2 with hya | hy2
    · -- `y = a`: transport membership through the partition perm
      have hmem : a ∈ s.free ++ (l₁ ++ a :: l₂) :=
        List.mem_append.mpr (Or.inr ha)
      rw [hperm.mem_iff, List.mem_map] at hmem
      obtain ⟨k, hk, heq⟩ := hmem
      exact ⟨k, List.mem_range.mp hk, hya.trans heq.symm⟩
    · exact hcars y hy2

/-- **Totality** (the sized-types payoff): with live blocks strictly below
    capacity, `alloc` never fails. -/
theorem totality {cl : Class} (_hsz : 0 < cl.sz) {s live}
    (h : ClTInv cl s live) (hcnt : live.length < cl.cnt) :
    (alloc cl s).isSome = true := by
  obtain ⟨_, _, hperm⟩ := h
  have hlen : s.free.length + live.length = s.m := by
    have := List.Perm.length_eq hperm
    simpa using this
  cases hfree : s.free with
  | cons x xs =>
      -- the pop branch never consults capacity: `isSome` computes
      simp only [alloc, hfree]
      rfl
  | nil =>
      rw [hfree] at hlen
      simp only [List.length_nil] at hlen
      simp only [alloc, hfree]
      rw [ite_eq_left (by omega : s.m < cl.cnt)]
      rfl

/-! ## The pool: adjacent class regions ("tiling") -/

/-- Lay out `(size, count)` pairs into adjacent class regions starting at
    `base`. The C runtime mirrors this table as const arrays. -/
def layout : List (Nat × Nat) → Addr → List Class
  | [],             _ => []
  | (sz, cnt) :: r, b => { base := b, sz, cnt } :: layout r (b + sz * cnt)

/-- Pool capacity: total bytes across all classes. -/
def capOf (spec : List (Nat × Nat)) : Nat :=
  (spec.map (fun (sz, cnt) => sz * cnt)).sum

/-- Every laid-out class lies inside `[b, b + capOf spec)`. -/
theorem in_region : ∀ (spec : List (Nat × Nat)) (b : Addr),
    ∀ cl ∈ layout spec b,
      b ≤ cl.base ∧ cl.base + cl.sz * cl.cnt ≤ b + capOf spec := by
  intro spec
  induction spec with
  | nil =>
      intro b cl hcl
      simp only [layout] at hcl
      cases hcl
  | cons hd tl ih =>
      obtain ⟨sz, cnt⟩ := hd
      intro b cl hcl
      simp only [layout] at hcl
      rcases (List.mem_cons (a := cl) (b := ({ base := b, sz, cnt } : Class))
        (l := layout tl (b + sz * cnt))).mp hcl with rfl | hcl
      · simp only [capOf, List.map_cons, List.sum_cons]
        exact ⟨Nat.le_refl _, Nat.add_le_add_left (Nat.le_add_right (sz * cnt) (capOf tl)) b⟩
      · obtain ⟨h1, h2⟩ := ih (b + sz * cnt) cl hcl
        simp only [capOf, List.map_cons, List.sum_cons]
        rw [← Nat.add_assoc]
        exact ⟨Nat.le_trans (Nat.le_add_right _ _) h1, h2⟩

/-- **No overlap, same class.** Distinct live blocks of one class cannot
    intersect: they are distinct grid blocks `base + k*sz`. -/
theorem live_disjoint_same {cl : Class} (hsz : 0 < cl.sz) {s live x y}
    (h : ClTInv cl s live) (hx : x ∈ live) (hy : y ∈ live) (hne : x ≠ y) :
    x + cl.sz ≤ y ∨ y + cl.sz ≤ x := by
  obtain ⟨i, hi, hx'⟩ := live_is_carved h hsz hx
  obtain ⟨j, hj, hy'⟩ := live_is_carved h hsz hy
  subst hx'; subst hy'
  rcases Nat.lt_trichotomy i j with ij | rfl | ij
  · exact Or.inl (blockAt_strict hsz ij)
  · exact absurd rfl hne
  · exact Or.inr (blockAt_strict hsz ij)

/-! ## The device instantiation

  Sizes from the ACTUAL compiled `LeanBareMetal/Device.lean` (observed via
  allocation counters + disassembly): `U32List.cons` nodes are
  header(8) + objptr(4) + u32(4) = 16 B; 0-field constructors (e.g. `nil`)
  are 8 B. Counts carry headroom over the program's peak live sets. -/

/-- Device size-class layout: four 8-byte blocks, sixteen 16-byte blocks. -/
def demoSpec : List (Nat × Nat) := [(8, 4), (16, 16)]

/-- Class regions: `[0,32)` and `[32,288)`; capacity 288 bytes. -/
def demoClasses : List Class := layout demoSpec 0

/-- The whole pool's traced state: one class state + live list each. -/
structure DemoState where
  s8  : ClState
  l8  : List Addr
  s16 : ClState
  l16 : List Addr

/-- Junk default, never reached (indices 0,1 exist). -/
def demoJunk : Class := { base := 0, sz := 8, cnt := 0 }

def demoC (i : Nat) : Class := demoClasses.getD i demoJunk

/-- Each class satisfies its traced invariant. -/
@[reducible]
def DemoWF (t : DemoState) : Prop :=
  ClTInv (demoC 0) t.s8 t.l8 ∧ ClTInv (demoC 1) t.s16 t.l16

theorem demoC0 : demoC 0 = { base := 0, sz := 8, cnt := 4 } := rfl
theorem demoC1 : demoC 1 = { base := 32, sz := 16, cnt := 16 } := rfl
theorem demoCap : capOf demoSpec = 288 := rfl

/-- A live 8-byte block ends inside its region `[0, 32]`. -/
private theorem blk8 {m i : Nat} (hi : i < m) (hm : m ≤ 4) : i * 8 + 8 ≤ 32 := by
  rw [show i * 8 + 8 = (i + 1) * 8 from
    ((Nat.add_mul i 1 8).trans (congrArg (fun x => i * 8 + x) (show (1 : Nat) * 8 = 8 from rfl))).symm]
  exact Nat.le_trans (Nat.mul_le_mul_right 8 (by omega : i + 1 ≤ m))
    (Nat.le_trans (Nat.mul_le_mul_right 8 hm) (by omega))

/-- A live 16-byte block ends inside its region `[32, 288]`. -/
private theorem blk16 {m j : Nat} (hj : j < m) (hm : m ≤ 16) : j * 16 + 16 ≤ 256 := by
  rw [show j * 16 + 16 = (j + 1) * 16 from
    ((Nat.add_mul j 1 16).trans (congrArg (fun x => j * 16 + x) (show (1 : Nat) * 16 = 16 from rfl))).symm]
  exact Nat.le_trans (Nat.mul_le_mul_right 16 (by omega : j + 1 ≤ m))
    (Nat.le_trans (Nat.mul_le_mul_right 16 hm) (by omega))

/-- **No overlap** (tiling + grid, for this device): a live 8-byte block and
    a live 16-byte block are separated (regions are adjacent), and both sit
    fully inside the pool. -/
theorem demo_disjoint (t : DemoState) (h : DemoWF t)
    {x y : Addr} (hx : x ∈ t.l8) (hy : y ∈ t.l16) :
    x + 8 ≤ y ∧ y + 16 ≤ capOf demoSpec := by
  obtain ⟨h0, h1⟩ := h
  rw [demoC0] at h0
  rw [demoC1] at h1
  have hc0 : t.s8.m ≤ 4 := by simp only [ClTInv] at h0; exact h0.1.1
  have hc1 : t.s16.m ≤ 16 := by simp only [ClTInv] at h1; exact h1.1.1
  obtain ⟨i, hi, hxe⟩ := live_is_carved h0 (by decide) hx
  obtain ⟨j, hj, hye⟩ := live_is_carved h1 (by decide) hy
  -- restate at the concrete grids (`hxe`/`hye` already see the concrete class)
  -- `blockAt` is a plain `def`: force delta-reduction through `simp`.
  -- the resulting `0 + k*sz` is a stuck `HAdd` node (kernel does not
  -- reduce it), so normalize it away before assembling the bounds
  simp only [blockAt] at hxe hye
  rw [Nat.zero_add] at hxe
  rw [hxe, hye, demoCap]
  -- the per-class block bounds, proved at top level (`blk8`/`blk16`): kernel
  -- numeral arithmetic blows its heartbeat budget inside this large context
  have h8 : i * 8 + 8 ≤ 32 := blk8 hi hc0
  have h16 : j * 16 + 16 ≤ 256 := blk16 hj hc1
  -- assemble without `omega`: its atom matching desyncs on the stuck
  -- `Nat.mul`/`HMul` forms in this goal
  refine ⟨?_, ?_⟩
  · have h : 32 ≤ 32 + j * 16 := Nat.le_add_right 32 (j * 16)
    exact Nat.le_trans h8 h
  · rw [Nat.add_assoc]
    refine Nat.le_trans (Nat.add_le_add_left h16 32) ?_
    exact Nat.le_of_eq rfl

/-! ## Executable smoke tests (the spec is non-vacuous; reuse really happens)

  Trace on the 16-byte class: allocate, allocate, free both (LIFO),
  reallocate twice: the reused addresses must be `48, 32` -- reverse of
  free order. This is exactly what the C will be required to do. -/

def traceDemo : List Addr := Id.run do
  let cl : Class := { base := 32, sz := 16, cnt := 16 }
  let s0 : ClState := { m := 0, free := [] }
  let some (a1, s1) := alloc cl s0 | unreachable!
  let some (a2, s2) := alloc cl s1 | unreachable!
  let s3 := release cl s2 a1
  let s4 := release cl s3 a2
  let some (b1, s5) := alloc cl s4 | unreachable!
  let some (b2, _) := alloc cl s5 | unreachable!
  [a1, a2, b1, b2]

#eval traceDemo -- expect [32, 48, 48, 32]

example : traceDemo = [32, 48, 48, 32] := by native_decide
example : capOf demoSpec = 288 := by native_decide
example : (layout demoSpec 0).length = 2 := by native_decide

end LeanBareMetal.Rt
