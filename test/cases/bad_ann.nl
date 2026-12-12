-- expect-error: must satisfy its annotation
step (_, (s, i)) = (s, (i :: Nat))
