-- expect-error: must satisfy its annotation
step (_, (s, i)) =
  if List Nat i
    then (s, (map (\x -> [x, x]) i :: List Nat))
    else (s, 0)
