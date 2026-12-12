-- expect-error: no clause of f matches
data Shape = Circle Nat | Rect Nat Nat
f (Circle r) = r
step (_, (s, i)) = (s, f i)
