-- input: [1, 4, 2]
-- output: [4, 3, 4]
step (_, (s, xs)) =
  (s, map (\x -> x + 3) (map (\x -> x < 17) (map (\x -> x * x + 2) xs)))
