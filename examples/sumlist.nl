-- Sum the numbers in the input list, written with direct recursion.
total [] = 0
total (x : xs) = x + total xs

step (_, (s, i)) = (s, total i)
