# Logical trees, without the Haskell numeral compression (spec §§2–3).
type Tree is Data:
  Zero{}
  Pair{+a: Tree, +b: Tree}

type Term is Data:
  Id{}
  Drop{}
  Fst{}
  Snd{}
  Both{+f: Term, +g: Term}
  Then{+f: Term, +g: Term}
  Iter{+f: Term}

def left(x: Tree) -> Tree:
  match x:
    case Zero{}:
      Zero{}
    case Pair{a, b}:
      a

def right(x: Tree) -> Tree:
  match x:
    case Zero{}:
      Zero{}
    case Pair{a, b}:
      b

# Keep n = left(x) explicit. Calls on subterms decrease t. Repeating
# the same iterator decreases n even when the new state grows.
def run(+t: Term, +n: Tree, +x: Tree) -> Tree:
  match t:
    case Id{}:
      x
    case Drop{}:
      Zero{}
    case Fst{}:
      left(x)
    case Snd{}:
      right(x)
    case Both{f, g}:
      Pair{run(f, n, x), run(g, n, x)}
    case Then{f, g}:
      +y = run(f, n, x)
      run(g, left(y), y)
    case Iter{f}:
      match n:
        case Zero{}:
          right(x)
        case Pair{a, b}:
          +s = right(x)
          run(t, b, Pair{b, run(f, left(s), s)})

def eval(t: Term, +x: Tree) -> Tree:
  run(t, left(x), x)

# Preserve the seed only when fuel is empty.
def keep_if_empty(n: Tree, s: Tree) -> Tree:
  match n:
    case Zero{}:
      s
    case Pair{a, b}:
      Zero{}

# The expansions in Core.Term, before composition normalization.
def one() -> Term:
  Both{Drop{}, Drop{}}

def test(p: Term) -> Term:
  Then{Both{p, one()}, Iter{Drop{}}}

def arms(f: Term, g: Term) -> Term:
  Then{Iter{Both{Drop{}, Then{Snd{}, f}}}, Iter{g}}

def cond(p: Term, f: Term, g: Term) -> Term:
  Then{Both{test(p), Both{one(), Id{}}}, arms(f, g)}

def pick(p: Tree, f: Term, g: Term, x: Tree) -> Tree:
  match p:
    case Zero{}:
      eval(f, x)
    case Pair{a, b}:
      eval(g, x)

def unit() -> Tree:
  Pair{Zero{}, Zero{}}

# Derived control in the source grammar.
def guarded(f: Term) -> Term:
  Iter{cond(Fst{}, Id{}, f)}

def repeat(h: Term) -> Term:
  Then{Both{Fst{}, Both{one(), Snd{}}}, Then{guarded(Then{Snd{}, h}), Snd{}}}

# Machine registers hold the flag and payload separately.
def resume(n: Tree, +h: Term, flag: Tree, +s: Tree) -> Tree:
  match n:
    case Zero{}:
      s
    case Pair{a, b}:
      match flag:
        case Zero{}:
          s
        case Pair{u, v}:
          +r = eval(h, s)
          resume(b, h, left(r), right(r))

def guarded_machine(n: Tree, f: Term, +s: Tree) -> Tree:
  resume(n, Then{f, Both{Fst{}, Id{}}}, left(s), s)

# Each pending return has the same continuation k on (saved variables, answer).
def unwind(+frames: Tree, +k: Term, +answer: Tree) -> Tree:
  match frames:
    case Zero{}:
      answer
    case Pair{saved, rest}:
      unwind(rest, k, eval(k, Pair{saved, answer}))

# State is (remaining frames, answer). Advance the stack and apply k.
def up(k: Term) -> Term:
  Both{Then{Fst{}, Snd{}}, Then{Both{Then{Fst{}, Fst{}}, Snd{}}, k}}

def ascent(k: Term) -> Term:
  Then{Both{Fst{}, Id{}}, Then{Iter{up(k)}, Snd{}}}
