-- input: [0, 1, 2, 3]
-- output: [3, 4, 7, 12]
step (_, (s, xs)) = (s, map (\x -> x * x + 3) xs)
