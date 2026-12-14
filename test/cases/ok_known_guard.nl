-- input: 3
-- output: 1
down n decreasing n
down n = if n < 1 then 1 else down (n / 2)
step (_, (s, i)) = (s, (down 4 :: (\r -> r == 1)))
