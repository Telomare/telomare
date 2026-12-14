-- input: 0
-- output: 0
f x = x * x + 1
step (_, (s, xs)) = (s, map f (map f (map f (map f (map f xs)))))
