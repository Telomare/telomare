-- expect-error: unbound name foo
step (_, (s, i)) = (s, foo i)
