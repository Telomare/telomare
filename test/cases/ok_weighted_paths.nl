-- input: 0
-- output: 1
-- input: (1, (1, 2))
-- output: ((1, 1), 1, 1, 1)
-- input: (0, ((0, 2), 0))
-- output: 1
-- Each branch visits disjoint subtrees. Across branches the left
-- subtree and its right child have comparable paths.
visit c [] = 1
visit c (l : r) =
  if c then (visit c l, visit c r)
  else case l of
    (x : xs) -> visit c xs
    _ -> 1
step (_, (s, i)) = case i of
  (c, t) -> (s, visit c t)
  _ -> (s, 1)
