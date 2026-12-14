-- input: 0
-- output: 1
-- input: (1, 2)
-- output: 4
-- input: ((1, 2), (3, 4))
-- output: 13
-- A non-spine traversal consumes a pair of disjoint input projections.
nodes [] = 0
nodes (l : r) = 1 + nodes l + nodes r
step (_, (s, i)) = (s, nodes (snd i, fst i))
