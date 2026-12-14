squares [] = 0
squares (x : xs) = x * x + squares xs
step (_, (s, i)) = (s, squares i)
