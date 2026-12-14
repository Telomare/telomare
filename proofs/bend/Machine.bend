# Tree representation of the reference instructions. A binary sequence
# represents composition and Pass represents the empty sequence.
import ./Spec.bend as S

type Code is Data:
  Pass{}
  Clear{}
  First{}
  Second{}
  Fork{+a: Code, +b: Code}
  Seq{+a: Code, +b: Code}
  Loop{+h: Code}

# Value selection only. Neither evaluation order nor cost is modeled.
def back(flag: S.Tree, stop: S.Tree, more: S.Tree) -> S.Tree:
  match flag:
    case S.Zero{}:
      stop
    case S.Pair{u,v}:
      more

def execute(+c: Code, +n: S.Tree, +x: S.Tree) -> S.Tree:
  match c:
    case Pass{}:
      x
    case Clear{}:
      S.Zero{}
    case First{}:
      S.left(x)
    case Second{}:
      S.right(x)
    case Fork{a,b}:
      S.Pair{execute(a,n,x), execute(b,n,x)}
    case Seq{a,b}:
      +y = execute(a,n,x)
      execute(b,S.left(y),y)
    case Loop{h}:
      match n:
        case S.Zero{}:
          S.right(x)
        case S.Pair{a,b}:
          +s = S.right(x)
          +r = execute(h,S.left(s),s)
          back(S.left(r),S.right(r),execute(c,b,S.Pair{b,S.right(r)}))

def run(c: Code, +x: S.Tree) -> S.Tree:
  execute(c,S.left(x),x)

# Structural lowering before shortcuts. The flag is always nonzero.
def lower(t: S.Term) -> Code:
  match t:
    case S.Id{}:
      Pass{}
    case S.Drop{}:
      Clear{}
    case S.Fst{}:
      First{}
    case S.Snd{}:
      Second{}
    case S.Both{a,b}:
      Fork{lower(a),lower(b)}
    case S.Then{a,b}:
      Seq{lower(a),lower(b)}
    case S.Iter{h}:
      Loop{Fork{Fork{Clear{},Clear{}},lower(h)}}
