-- input: [1, 2, 3]
-- output: [2, 3, 4]
-- input: 0
-- output: 0
step (_, (s, i)) = (s, (map (\x -> x + 1) i :: (\r -> length r == length i)))
