-- expect-error: must satisfy its annotation
step (_, (s, i)) = (s, (map (\x -> x + 1) i :: (\r -> length r == length i + 1)))
