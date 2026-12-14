-- expect-error: must satisfy its annotation
even x = x % 2 == 0
step (_, (s, i)) = if even i then (s, (i :: even)) else (s, (i :: even))
