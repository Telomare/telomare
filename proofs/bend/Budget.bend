# One component of Reference time (§6.3), counted in fuel tests.
import ./Spec.bend as S

type Count is Data:
  None{}
  Next{+n: Count}

type Trace is Data:
  Stopped{+s: S.Tree}
  Exhausted{+s: S.Tree}
  Step{+rest: Trace}

# Start with a nonzero flag. A zero body flag exits even on the last
# trip. Exhaustion after a continuation incurs one further test.
def trace(n: S.Tree, +h: S.Term, flag: S.Tree, s: S.Tree) -> Trace:
  match n flag:
    case S.Zero{} S.Zero{}:
      Stopped{s}
    case S.Zero{} S.Pair{u,v}:
      Exhausted{s}
    case S.Pair{a,b} S.Zero{}:
      Stopped{s}
    case S.Pair{a,b} S.Pair{u,v}:
      +r = S.eval(h,s)
      Step{trace(b,h,S.left(r),S.right(r))}

def answer(t: Trace) -> S.Tree:
  match t:
    case Stopped{s}:
      s
    case Exhausted{s}:
      s
    case Step{rest}:
      answer(rest)

def tests(t: Trace) -> Count:
  match t:
    case Stopped{s}:
      None{}
    case Exhausted{s}:
      Next{None{}}
    case Step{rest}:
      Next{tests(rest)}

def limit(n: S.Tree) -> Count:
  match n:
    case S.Zero{}:
      Next{None{}}
    case S.Pair{a,b}:
      Next{limit(b)}

type Decision is Data:
  Yes{}
  No{}

def fits(a: Count, b: Count) -> Decision:
  match a b:
    case None{} y:
      Yes{}
    case Next{x} None{}:
      No{}
    case Next{x} Next{y}:
      fits(x,y)
