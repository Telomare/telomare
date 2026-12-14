-- expect-error: must satisfy its annotation
step (_, (s, i)) =
  if Nat i then (s, (i :: Nat)) else (s, (i :: Nat))
