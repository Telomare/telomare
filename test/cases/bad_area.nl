-- expect-error: argument 1 of area must satisfy its signature
data Shape = Circle Nat | Rect Nat Nat
area :: Shape -> Nat
area (Circle r) = 3 * r * r
area (Rect w h) = w * h
step (_, (s, i)) = (s, area i)
