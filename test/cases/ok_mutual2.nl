-- input: [1, 2, 3, 4, 5]
-- output: [[1, 3, 5], 2, 4]
-- Mutual recursion with calls that are not tail calls.
odds [] = []
odds (x : xs) = x : evens xs

evens [] = []
evens (_ : xs) = odds xs

step (_, (s, i)) = (s, (odds i, evens i))
