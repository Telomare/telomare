-- input: 0
-- output: 0
-- input: [0, 0, 0]
-- output: 0
-- input: [1, 0, 2, 0, 3]
-- output: [1, 2, 3]
-- Tail calls skip zeros without disturbing the pending non-tail returns.
keep [] = []
keep (x : xs) = if x then x : keep xs else keep xs
step (_, (s, i)) = (s, keep i)
