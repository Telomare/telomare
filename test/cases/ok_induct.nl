-- input: [1, 2, 3]
-- output: [2, 3, 4]
-- input: [(1, 1)]
-- output: 0
step (_, (s, i)) =
  if List Nat i
    then (s, (map (\x -> x + 1) i :: List Nat))
    else (s, 0)
