-- input: 3
-- output: (63, 21)
-- input: 0
-- output: 1
-- The first equation forces b = 19 mod 20 but b <= 18.
-- The second expression cannot take either value in [8,9].
step ((a,b), (s, i)) =
  (s, ((20 * a + 21 * b :: (\r -> not (r == 379))),
       (5 * a + 7 * b :: (\r -> r < 8 || r > 9))))
