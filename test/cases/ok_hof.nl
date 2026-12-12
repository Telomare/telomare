-- input: [1, 2, 3, 4]
-- output: (22, [3, 4], 4)
-- input: []
-- output: 2
-- Higher-order functions are specialized away (item 10).
twice f = compose f f

step (_, (s, i)) =
  if List Nat i
    then (s, (sum (map (twice (\x -> x + x)) (filter (\x -> x < 3) i))
               + foldr (\x acc -> x + acc) 0 i + 4 * length (filter (\x -> x > 4) i)
             , filter (\x -> x > 2) i
             , length i))
    else (s, 0)
