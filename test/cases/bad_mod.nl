-- expect-error: the precondition of mod must hold
step (_, (s, i)) = (s, 10 mod i)
