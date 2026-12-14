-- expect-error: cannot bound the recursion of f
f n = (1 :: (\x -> if f n then 1 else 1))
step (_, (s, i)) = (s, f i)
