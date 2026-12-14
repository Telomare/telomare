-- input: 2
-- output: (2, 2)
-- input: 3
-- output: (5, 1)
-- input: (1, 0)
-- output: 1
step (_, (s, i)) =
  let a = if Nat (i + s) then (i + s :: Nat) else 0
      b = if Nat (i - s) then (i - s :: Nat) else 0
  in (i, (a, b))
