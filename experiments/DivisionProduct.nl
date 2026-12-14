product [] = 1
product (x : xs) = x * product xs
step (_, (s, i)) = (s, product i)
