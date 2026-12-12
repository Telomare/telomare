-- input: (12, 18)
-- output: 6
-- input: (17, 5)
-- output: 1
-- input: 0
-- output: 0
gcd a b decreasing b
gcd a 0 = a
gcd a b = gcd b (a mod b)

step (_, (s, i)) = case i of
  (a, b) -> (s, gcd a b)
  _ -> (s, 0)
