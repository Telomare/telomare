-- Euclid's algorithm with a stated measure (spec 11.3).
gcd a b decreasing b
gcd a 0 = a
gcd a b = gcd b (a mod b)

-- The input can be any tree (8.5); anything that is not a pair gives 0.
step (_, (s, i)) = case i of
  (a, b) -> (s, gcd a b)
  _ -> (s, 0)
