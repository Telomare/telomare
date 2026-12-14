-- input: [2, 3]
-- output: (1, 3)
-- input: 0
-- output: (1, 1)
ones 0 = 1
ones (_ : xs) = ones xs

positive 0 = 1
positive (_ : xs) = positive xs + 1

step (_, (s, i)) =
  (s, ((ones i :: (\r -> r == 1)), (positive i :: (\r -> r > i))))
