-- expect-error: must satisfy its annotation
-- The interval includes 10 at a = 2, b = 0.
step ((a,b), (s, i)) = (s, (5 * a + 7 * b :: (\r -> r < 8 || r > 10)))
