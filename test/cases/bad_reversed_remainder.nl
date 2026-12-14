-- expect-error: must satisfy its annotation
multiple x y = x % y == 0
step (_, (s, i)) =
  (s, if multiple i s then (s :: (\x -> multiple x i)) else 0)
