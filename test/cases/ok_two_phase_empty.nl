-- input: 0
-- output: 0
-- input: 64
-- output: 64
-- input: [4, 3, 2, 1]
-- output: 4
-- No captured variables. Empty frames form a compressed numeral.
count [] = 0
count (_ : xs) = 1 + count xs
step (_, (s, i)) = (s, count i)
