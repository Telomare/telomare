-- input: 4
-- output: 1
-- input: 7
-- output: 0
-- input: [1, 2]
-- output: 1
-- Mutual recursion, tail calls only, along the right spine (11.1, 11.2).
even 0 = 1
even (_ : n) = odd n

odd 0 = 0
odd (_ : n) = even n

step (_, (s, i)) = (s, even i)
