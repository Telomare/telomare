-- input: 2
-- output: 2
-- input: (1, 0)
-- output: 0
-- Matching s at zero makes the abstract sum equal to i.
step (_, (s, i)) =
  if Nat (i + s) then (s, if s then 0 else (i + s :: Nat)) else (s, 0)
