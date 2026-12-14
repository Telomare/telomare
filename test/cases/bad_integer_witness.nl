-- expect-error: must satisfy its annotation
-- a = 19 and b = 0 is a witness.
step ((a,b), (s, i)) = (s, (20 * a + 21 * b :: (\r -> not (r == 380))))
