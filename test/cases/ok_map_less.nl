-- input: [7, 8, 9]
-- output: (1, 2)
-- input: [8, 9]
-- output: 2
step (_, (s, xs)) = (s, map (\x -> x < 8) xs)
