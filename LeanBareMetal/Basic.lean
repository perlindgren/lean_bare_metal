/-
  Model of the computation the firmware performed in an earlier revision
  of `src/main.c`: a sieve counting primes below 1000.

  Keeping a Lean mirror of firmware computations gives a golden reference
  to check the C program (or a future extracted one) against.
-/
namespace LeanBareMetal

def isPrime (n : Nat) : Bool :=
  2 ≤ n && (List.range' 2 (n - 2)).all (fun d => n % d != 0)

/-- All primes `p` with `2 ≤ p < limit`. -/
def primesBelow (limit : Nat) : List Nat :=
  (List.range limit).filter isPrime

/-- The C sieve's headline number: 168 primes below 1000. -/
example : (primesBelow 1000).length == 168 := by native_decide

end LeanBareMetal
