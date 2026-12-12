-- expect-error: no alternative of this case matches
step (_, (s, i)) = case i of
  [a, b] -> (s, a + b)
