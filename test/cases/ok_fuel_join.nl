-- input: 0
-- output: 1
-- input: 4
-- output: 9
-- The second child has zero measure. Both branches resume at a join.
walk n decreasing n
walk n = if n == 0 then 1 else
  let x = if n < 2 then walk 0 else walk (n - 1)
  in x + walk 0 + 1
step (_, (s, i)) = (s, walk i)
