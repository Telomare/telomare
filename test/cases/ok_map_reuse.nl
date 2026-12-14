-- input: [1, 2, 3]
-- output: [2, 6, 12]
step (_, (s, xs)) = (s, map (\x -> x * x + x) xs)
