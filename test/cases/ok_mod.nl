-- input: 3
-- output: 1
-- input: 0
-- output: 0
step (_, (s, i)) = (s, if i > 0 then 10 mod i else 0)
