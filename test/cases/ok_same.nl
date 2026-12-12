-- input: ((1, 2), (1, 2))
-- output: 1
-- input: ((1, 2), (1, 3))
-- output: 0
-- input: 0
-- output: 1
-- Structural equality needs tree recursion on arbitrary input (2.4).
step (_, (s, i)) = (s, same (fst i) (snd i))
