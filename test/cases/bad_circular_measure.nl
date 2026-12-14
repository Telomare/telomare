-- expect-error: the measure must decrease
-- The callee's impossible promise must not discharge its own descent.
f n ensures \r -> 0 decreasing n
f n = f n
step (_, (s, i)) = (s, f i)
