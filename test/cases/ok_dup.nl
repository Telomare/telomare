-- input: [1, 2, 3]
-- output: 8
-- Structural, but both calls take the same tail: the number of calls is
-- exponential, and so is the fuel.
dup [] = 1
dup (_ : xs) = dup xs + dup xs

step (_, (s, i)) = (s, dup i)
