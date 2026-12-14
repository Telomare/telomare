-- expect-error: must satisfy its annotation
carry x 0 = x
carry x (_ : xs) = carry (x + 1) xs
step (_, (s, i)) = (s, (carry s i :: (\r -> r == s)))
