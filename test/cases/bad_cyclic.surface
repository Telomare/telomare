-- expect-error: is used before it has a value
-- The definitions of a let see themselves (13.7), so this i is its own.
step (_, (s, i)) = let i = i + 1 in (s, i)
