-- A running total: the state is the sum of the inputs so far.
step (_, (s, i)) = (s + i, s + i)
