-- input: [0, 1, 2, 3]
-- output: (1, 1, 2)
step (_, (s, xs)) = (s, map (\x -> let t = x + 1 in t * t + 1 < 8) xs)
