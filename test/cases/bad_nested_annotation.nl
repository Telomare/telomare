-- expect-error: must satisfy its annotation
p x = (1 :: (\y -> 0))
step (_, (s, i)) = (s, (i :: p))
