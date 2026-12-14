-- input: [1, 2]
-- output: [[2, 3], 5, 10]
step (_, (s, xs)) =
  let ys = map (\x -> x + 1) xs
  in (s, (ys, map (\x -> x * x + 1) ys))
