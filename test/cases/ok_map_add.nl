-- input: [0, 1, 2, 3]
-- output: [7, 8, 9, 10]
-- input: 3
-- output: [7, 7, 7]
step (_, (s, xs)) = (s, map (\x -> x + 7) xs)
