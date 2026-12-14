-- expect-error: must satisfy its annotation
p x = x + 18446744073709551616 == x
step (_, (s, i)) = (s, (i :: p))
