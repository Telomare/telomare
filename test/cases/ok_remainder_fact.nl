-- input: 4
-- output: 4
-- input: 5
-- output: 0
-- input: 0
-- output: 0
-- Matching i between the guard and the call refines the cached operand.
multiple x y = x % y == 0
keep x y requires multiple x y
keep x y = x
step (_, (s, i)) =
  if multiple i (s + 2)
    then if i then (s, keep i (s + 2)) else (s, 0)
    else (s, 0)
