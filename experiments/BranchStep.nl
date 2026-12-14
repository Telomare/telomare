-- Choose a value, then consume it alongside state retained across the join.
step (_, (s, i)) =
  let x = if i then snd s else (s, i)
  in (s, (fst x, snd x))
