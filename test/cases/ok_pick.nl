-- input: (1, [1, 2, 3])
-- output: [2, 3, 4]
-- input: (0, [1, 2, 3])
-- output: [0, 1, 2]
-- input: 0
-- output: 0
inc x = x + 1
dec x = x - 1
pick c = if c then inc else dec
step (_, (s, i)) = case i of
  (c, xs) -> (s, map (pick c) xs)
  _ -> (s, 0)
