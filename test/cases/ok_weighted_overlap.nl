-- input: 0
-- output: (1, 1)
-- input: (5, 1)
-- output: (10, 6)
-- The first pair overlaps at the tail of the left input. The second
-- has disjoint paths of unequal depth, with the shorter path last.
sizeOf [] = 0
sizeOf (l : r) = 1 + sizeOf l + sizeOf r
step (_, (s, i)) =
  let t = snd (fst i)
  in (s, (sizeOf (t, fst i), sizeOf (t, snd i)))
