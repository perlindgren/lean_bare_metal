/-
  A toy register machine: the "QEMU" end of a future Lean <-> C story.

  `step` is the instruction semantics, `run` the execution loop, in the
  same shape a Cortex-M3 executor would eventually take. The flagship
  program computes 42, mirroring `guard = 42` in `src/main.c`.
-/
namespace LeanBareMetal.Machine

inductive Instr where
  | mov (rd : Fin 8) (imm : Int)
  | add (rd : Fin 8) (imm : Int)
  | jnz (rs : Fin 8) (delta : Int) -- jump if register is non-zero
  | halt
  deriving Repr, BEq

structure State where
  regs : Fin 8 → Int
  pc   : Nat

def State.fresh : State := ⟨fun _ => 0, 0⟩

def State.getReg (s : State) (r : Fin 8) : Int := s.regs r

def State.setReg (s : State) (r : Fin 8) (v : Int) : State :=
  { s with regs := fun i => if i = r then v else s.regs i }

/-- One instruction; `none` means the machine stopped (halt or bad pc). -/
def step (prog : Array Instr) (s : State) : Option State :=
  match prog[s.pc]? with
  | some (.mov r v) =>
      let s' := s.setReg r v
      some { s' with pc := s.pc + 1 }
  | some (.add r v) =>
      let s' := s.setReg r (s.getReg r + v)
      some { s' with pc := s.pc + 1 }
  | some (.jnz r d) =>
      if s.getReg r == 0 then
        some { s with pc := s.pc + 1 }
      else
        let next := (s.pc : Int) + 1 + d
        if 0 ≤ next then some { s with pc := next.toNat } else none
  | some .halt => none
  | none => none

/-- Execute for at most `fuel` steps; a stuck machine halts early. -/
def run (prog : Array Instr) : Nat → State → State
  | 0, s => s
  | fuel + 1, s =>
      match step prog s with
      | some s' => run prog fuel s'
      | none => s

def r1 : Fin 8 := ⟨1, by omega⟩
def r2 : Fin 8 := ⟨2, by omega⟩
def r3 : Fin 8 := ⟨3, by omega⟩

/-- 7 * 6 by repeated addition. -/
def mulProg : Array Instr :=
  #[ .mov r1 6      -- counter
    , .mov r2 7      -- multiplicand
    , .mov r3 0      -- accumulator
    , .add r3 7      -- loop: acc += 7
    , .add r1 (-1)   --       counter -= 1
    , .jnz r1 (-3)   --       if counter /= 0 goto loop (rel. to next insn)
    , .halt
    ]

example : (run mulProg 1000 State.fresh).getReg r3 == 42 := by native_decide

end LeanBareMetal.Machine
