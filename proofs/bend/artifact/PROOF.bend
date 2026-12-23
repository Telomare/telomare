import ../Spec.bend as S
import ./Num.bend as N
import ./Counter.bend as C
import ./LAWS.bend as L

def reverse(+x: S.Tree, +y: S.Tree, e: {x == y : S.Tree}) -> {y == x : S.Tree}:
  %e : {_ == x : S.Tree}
  {==}

def L.add_trip(p):
  {==}

def L.add_loop(n, p):
  match n:
    case S.Zero{}:
      {==}
    case S.Pair{a, b}:
      L.add_loop(b, S.Pair{S.Zero{}, p})

def L.add_trees(a, b):
  +one = {S.Pair{S.Zero{}, S.Zero{}} : S.Tree}
  %reverse(S.run(S.Iter{C.t20()}, b, S.Pair{b, S.Pair{one, a}}), S.Pair{one, N.shift(b, a)}, L.add_loop(b, a)) :
    {S.right(_) == N.shift(b, a) : S.Tree}
  {==}

law succ_left:
  for +m: N.Nat
  for +n: N.Nat
  {N.plus(N.Succ{m}, n) == N.Succ{N.plus(m, n)} : N.Nat}

def succ_left(m, n):
  match n:
    case N.Z{}:
      {==}
    case N.Succ{p}:
      %succ_left(m, p) : {N.Succ{N.plus(N.Succ{m}, p)} == N.Succ{_} : N.Nat}
      {==}

# shift on numerals is addition.
law shift_numerals:
  for +n: N.Nat
  for +m: N.Nat
  {N.shift(N.nat(n), N.nat(m)) == N.nat(N.plus(m, n)) : S.Tree}

def shift_numerals(n, m):
  match n:
    case N.Z{}:
      {==}
    case N.Succ{p}:
      %succ_left(m, p) : {N.shift(N.nat(p), N.nat(N.Succ{m})) == N.nat(_) : S.Tree}
      shift_numerals(p, N.Succ{m})

def L.add_numerals(m, n):
  %reverse(S.eval(C.add(), S.Pair{N.nat(m), N.nat(n)}), N.shift(N.nat(n), N.nat(m)), L.add_trees(N.nat(m), N.nat(n))) :
    {_ == N.nat(N.plus(m, n)) : S.Tree}
  shift_numerals(n, m)

def L.counter_step(u, s, i):
  +y = {S.Pair{N.nat(s), N.nat(i)} : S.Tree}
  +r = {N.nat(N.plus(s, i)) : S.Tree}
  %reverse(S.eval(C.add(), y), r, L.add_numerals(s, i)) :
    {S.Pair{_, S.eval(C.add(), y)} == S.Pair{r, r} : S.Tree}
  %reverse(S.eval(C.add(), y), r, L.add_numerals(s, i)) :
    {S.Pair{r, _} == S.Pair{r, r} : S.Tree}
  {==}
