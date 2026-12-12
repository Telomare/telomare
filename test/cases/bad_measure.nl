-- expect-error: the measure must decrease
gcd a b decreasing a
gcd a 0 = a
gcd a b = gcd b (a mod b)
step (_, (s, i)) = (s, gcd i 3)
