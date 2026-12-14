-- input: [1, 2]
-- output: 2
-- input: 0
-- output: 0
carry x 0 = x
carry x (_ : xs) = carry (x + 1) xs
step (_, (s, i)) = (s, (carry s i :: (\r -> r == s + i)))
