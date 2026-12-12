-- expect-error: the result of wrap must satisfy its signature
wrap :: Nat -> Nat
wrap x = [x]
step (_, (s, i)) = (s, if Nat i then wrap i else 0)
