-- expect-error: 10.4c
go k [] = k []
go k (x : xs) = go (\r -> k (x : r)) xs
step (_, (s, i)) = (s, go id i)
