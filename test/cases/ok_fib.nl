-- input: 7
-- output: 13
-- input: 0
-- output: 0
fib n decreasing n
fib n = if n < 2 then n else fib (n - 1) + fib (n - 2)
step (_, (s, i)) = (s, fib i)
