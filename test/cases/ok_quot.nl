-- input: (5, 2)
-- output: (2, 5)
-- input: (2, 5)
-- output: (2, 5)
-- input: 7
-- output: 7
-- pairs up to order: the canonical form has the smaller part first
norm (a, b) = if b < a then (b, a) else (a, b)
norm x = x
step (_, (s, i)) = (s, (norm i :: fixedBy norm))
