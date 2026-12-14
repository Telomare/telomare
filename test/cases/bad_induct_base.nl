-- expect-error: must satisfy its annotation
ones 0 = 0
ones (_ : xs) = ones xs
step (_, (s, i)) = (s, (ones i :: (\r -> r == 1)))
