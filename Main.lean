import LeanBareMetal

def main : IO Unit := do
  IO.println s!"primes below 1000: {(LeanBareMetal.primesBelow 1000).length}"
  let s := LeanBareMetal.Machine.run LeanBareMetal.Machine.mulProg 1000
    LeanBareMetal.Machine.State.fresh
  IO.println s!"toy machine result (r3): {s.getReg LeanBareMetal.Machine.r3}"
