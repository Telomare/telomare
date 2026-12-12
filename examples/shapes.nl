-- Data, predicates and input validation (spec 9.3, 12.3).
data Shape = Circle Nat | Rect Nat Nat

area :: Shape -> Nat
area (Circle r) = 3 * r * r
area (Rect w h) = w * h

addAll n xs = map (\x -> x + n) xs

-- The input can be any tree (8.5), so it is checked before use.
step (_, (s, i)) =
  if List Shape i
    then (s, addAll 1 (map area i))
    else (s, 0)
