-- input: 10
-- output: 10
-- input: 0
-- output: 0
-- Two recursive calls whose measures sum to the caller's (11.3a): the
-- number of calls is linear in n, and the compiler proves it.
spread n decreasing n
spread n = if n < 2 then n else spread (n / 2) + spread (n - n / 2)

step (_, (s, i)) = (s, spread i)
