-- expect-error: must satisfy its annotation
down n decreasing n
down n = if n < 1 then 1 else down (n - 1)
step (_, (s, i)) = (s, (down 2 :: (\r -> r == 2)))
