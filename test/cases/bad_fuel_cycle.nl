-- expect-error: cyclic dependency in the measure
f n decreasing g n
f 0 = 0
f n = f (n - 1)
g n = f n
step (_, (s, i)) = (s, f i)
