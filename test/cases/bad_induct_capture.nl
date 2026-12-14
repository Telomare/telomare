-- expect-error: must satisfy its annotation
ones 0 = 1
ones (_ : xs) = ones xs
step (_, (s, i)) = (s, (ones i :: (\r -> r == s)))
