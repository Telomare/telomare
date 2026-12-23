import ../Spec.bend as S

# Unary numbers and the trees that encode them (spec §2: n = (0,(0,...))).
type Nat is Data:
  Z{}
  Succ{+p: Nat}

def plus(m: Nat, +n: Nat) -> Nat:
  match n:
    case Z{}:
      m
    case Succ{p}:
      Succ{plus(m, p)}

def nat(+n: Nat) -> S.Tree:
  match n:
    case Z{}:
      S.Zero{}
    case Succ{p}:
      S.Pair{S.Zero{}, nat(p)}

# Prepend one zero to y for each node on the right spine of n.
def shift(+n: S.Tree, y: S.Tree) -> S.Tree:
  match n:
    case S.Zero{}:
      y
    case S.Pair{a, b}:
      shift(b, S.Pair{S.Zero{}, y})
