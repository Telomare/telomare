-- input: 5
-- output: 5
-- input: (1, 2)
-- output: 0
step (_, (s, i)) = (s, if Nat i then (i :: Nat) else 0)
