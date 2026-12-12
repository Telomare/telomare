-- input: [1, 2, 3]
-- output: 0
-- input: [4, 5]
-- output: [3, 2, 1]
-- input: 0
-- output: [5, 4]
-- tail recursion over a list with an accumulator; local definitions
rev xs = let go [] acc = acc
             go (y : ys) acc = go ys (y : acc)
         in go xs []
step (_, (s, i)) = (rev i, s)
