-- expect-error: cannot bound the recursion of loop
loop x = loop x
step (_, (s, i)) = (s, loop i)
