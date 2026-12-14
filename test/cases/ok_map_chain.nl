-- input: [0, 1, 2, 3]
-- output: (1, 1, 2)
step (_, (s, xs)) = (s, map (\x -> x < 8) (map (\x -> x * x + 1) (map (\x -> x + 1) xs)))
