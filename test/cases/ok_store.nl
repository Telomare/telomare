-- input: 3
-- output: 110
-- input: 4
-- output: 111
-- Definitions without parameters are evaluated once (13.8); lets are
-- stores whose definitions see each other (13.7).
base = 100 + 7

step (_, (s, i)) =
  let y = triple i
      triple n = n + offset
      offset = base
  in (y, y)
