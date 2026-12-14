# Reference charges (§6.3). Count is unary proof arithmetic.
import ./Budget.bend as B
import ./Spec.bend as S
import ./Machine.bend as M

def plus(a: B.Count, b: B.Count) -> B.Count:
  match a:
    case B.None{}:
      b
    case B.Next{n}:
      B.Next{plus(n,b)}

def positive(a: B.Count) -> B.Count:
  match a:
    case B.None{}:
      B.Next{B.None{}}
    case B.Next{n}:
      a

def length(x: S.Tree) -> B.Count:
  match x:
    case S.Zero{}:
      B.None{}
    case S.Pair{a,b}:
      B.Next{length(b)}

# Count halvings to zero. Each nonempty spine loses at least one node.
def half(x: S.Tree) -> S.Tree:
  match x:
    case S.Zero{}:
      S.Zero{}
    case S.Pair{a,b}:
      match b:
        case S.Zero{}:
          S.Zero{}
        case S.Pair{c,d}:
          S.Pair{S.Zero{},half(d)}

def bits(fuel: S.Tree, x: S.Tree) -> B.Count:
  match fuel x:
    case S.Zero{} y:
      B.None{}
    case S.Pair{a,b} S.Zero{}:
      B.None{}
    case S.Pair{a,b} S.Pair{c,d}:
      B.Next{bits(b,half(x))}

def numeral(x: S.Tree) -> B.Decision:
  match x:
    case S.Zero{}:
      B.Yes{}
    case S.Pair{a,b}:
      match a:
        case S.Zero{}:
          numeral(b)
        case S.Pair{u,v}:
          B.No{}

def twice(d: B.Count) -> B.Count:
  match d:
    case B.None{}:
      B.None{}
    case B.Next{v}:
      B.Next{B.Next{twice(v)}}

def threshold(d: B.Count) -> B.Count:
  match d:
    case B.None{}:
      B.Next{B.None{}}
    case B.Next{v}:
      twice(threshold(v))

def below(x: S.Tree, n: B.Count) -> B.Decision:
  match x n:
    case y B.None{}:
      B.No{}
    case S.Zero{} B.Next{m}:
      B.Yes{}
    case S.Pair{a,b} B.Next{m}:
      below(b,m)

# The predictor sees only two heads and the supplied digit bound.
def prefix(x: S.Tree, width: B.Count) -> B.Count:
  match x:
    case S.Zero{}:
      B.None{}
    case S.Pair{a,b}:
      match a b:
        case S.Pair{u,v} t:
          B.None{}
        case S.Zero{} S.Zero{}:
          B.Next{B.None{}}
        case S.Zero{} S.Pair{c,d}:
          match c d:
            case S.Pair{u,v} t:
              B.None{}
            case S.Zero{} S.Zero{}:
              B.Next{B.Next{B.None{}}}
            case S.Zero{} S.Pair{u,v}:
              width

def exact(is_num: B.Decision, width: B.Count) -> B.Count:
  match is_num:
    case B.Yes{}:
      width
    case B.No{}:
      B.None{}

type Mode is Data:
  Measure{}
  Predict{}

def price(m: Mode, +x: S.Tree, w: S.Tree) -> B.Count:
  match m:
    case Measure{}:
      exact(numeral(x),bits(x,x))
    case Predict{}:
      prefix(x,length(w))

# A split is free unless it creates a compressed tail. Explicit snd
# additionally costs at least one unit of time. Make always creates a cell.
type Metric is Data:
  Time{}
  Allocation{}

type Events is Data:
  Empty{}
  Tick{}
  Split{+x: S.Tree}
  Tail{+x: S.Tree}
  Make{+x: S.Tree}
  Both{+l: Events, +r: Events}

def tick(k: Metric) -> B.Count:
  match k:
    case Time{}:
      B.Next{B.None{}}
    case Allocation{}:
      B.None{}

def tail(k: Metric, size: B.Count) -> B.Count:
  match k:
    case Time{}:
      positive(size)
    case Allocation{}:
      size

# Only a zero head permits the original value to be compressed.
def child(x: S.Tree) -> S.Tree:
  match x:
    case S.Zero{}:
      S.Zero{}
    case S.Pair{a,b}:
      S.keep_if_empty(a,b)

def total(e: Events, +k: Metric, +m: Mode, +w: S.Tree) -> B.Count:
  match e:
    case Empty{}:
      B.None{}
    case Tick{}:
      tick(k)
    case Split{x}:
      price(m,child(x),w)
    case Tail{x}:
      tail(k,price(m,child(x),w))
    case Make{x}:
      positive(price(m,x,w))
    case Both{l,r}:
      plus(total(l,k,m,S.left(w)),total(r,k,m,S.right(w)))

def continue_if(flag: S.Tree, e: Events) -> Events:
  match flag:
    case S.Zero{}:
      Empty{}
    case S.Pair{a,b}:
      e

# Only selected events contribute. This specifies a logical trace, not
# an efficient execution algorithm. The inputs and flags use exact values.
def events(+c: M.Code, +n: S.Tree, +x: S.Tree) -> Events:
  match c:
    case M.Pass{}:
      Empty{}
    case M.Clear{}:
      Tick{}
    case M.First{}:
      Tick{}
    case M.Second{}:
      Tail{x}
    case M.Seq{a,b}:
      +y = M.execute(a,n,x)
      Both{events(a,n,x),events(b,S.left(y),y)}
    case M.Fork{a,b}:
      +y = M.execute(a,n,x)
      +z = M.execute(b,n,x)
      Both{Both{events(a,n,x),events(b,n,x)},Make{S.Pair{y,z}}}
    case M.Loop{h}:
      match n:
        case S.Zero{}:
          Both{Tick{},Split{x}}
        case S.Pair{a,b}:
          +s = S.right(x)
          +r = M.run(h,s)
          +y = {S.Pair{b,S.right(r)} : S.Tree}
          Both{Both{Tick{},Split{x}},
            Both{Both{events(h,S.left(s),s),Split{r}},
              continue_if(S.left(r),Both{Both{Tail{n},Make{y}},events(c,b,y)})}}

def charge(c: M.Code, +x: S.Tree, k: Metric, m: Mode, w: S.Tree) -> B.Count:
  total(events(c,S.left(x),x),k,m,w)

type Void is Data:

type Unit is Data:
  Trivial{}

def refute(d: B.Decision) -> Data:
  match d:
    case B.No{}:
      Unit
    case B.Yes{}:
      Void

def absurd(p: {B.No{} == B.Yes{} : B.Decision}) -> Void:
  %p : refute(_)
  Trivial{}

# Schedules supply one digit bound at each pricing site. Internal nodes
# split the schedule just as total does. A valid width d covers the
# logical spine strictly below 2^d, independently of the representation.
def covers(x: S.Tree, w: S.Tree) -> Type:
  {below(x,threshold(length(w))) == B.Yes{} : B.Decision}

type Joint<-A: Type, -D: Type> is Type:
  Join{l: A, r: D}

def valid(e: Events, +w: S.Tree) -> Type:
  match e:
    case Empty{}:
      Unit
    case Tick{}:
      Unit
    case Split{x}:
      covers(child(x),w)
    case Tail{x}:
      covers(child(x),w)
    case Make{x}:
      covers(x,w)
    case Both{l,r}:
      Joint<valid(l,S.left(w)),valid(r,S.right(w))>

# A conservative witness. Using the full spine length as the number of
# digits is wasteful but always sufficient. This is a logical schedule,
# independent of the compiler's compact propagated widths.
def schedule(e: Events) -> S.Tree:
  match e:
    case Empty{}:
      S.Zero{}
    case Tick{}:
      S.Zero{}
    case Split{x}:
      child(x)
    case Tail{x}:
      child(x)
    case Make{x}:
      x
    case Both{l,r}:
      S.Pair{schedule(l),schedule(r)}

def bound(c: M.Code, +x: S.Tree, k: Metric) -> B.Count:
  +e = events(c,S.left(x),x)
  total(e,k,Predict{},schedule(e))

# A direct one-step accounting rule, independent of event generation.
# With positive fuel the input is necessarily an ordinary pair. Its split
# is free. A body result or an exhausted input can be a compressed numeral.
def split_cost(+x: S.Tree) -> B.Count:
  exact(numeral(x),bits(S.right(x),S.right(x)))

def measured(c: M.Code, x: S.Tree, k: Metric) -> B.Count:
  charge(c,x,k,Measure{},S.Zero{})

def if_running(flag: S.Tree, cost: B.Count) -> B.Count:
  match flag:
    case S.Zero{}:
      B.None{}
    case S.Pair{u,v}:
      cost

def transition(+h: M.Code, +n: S.Tree, +s: S.Tree, +k: Metric) -> B.Count:
  match n:
    case S.Zero{}:
      plus(tick(k),split_cost(S.Pair{n,s}))
    case S.Pair{a,b}:
      +r = M.run(h,s)
      +y = {S.Pair{b,S.right(r)} : S.Tree}
      made = positive(exact(numeral(y),bits(y,y)))
      step = plus(tail(k,split_cost(n)),made)
      plus(tick(k),plus(plus(measured(h,s,k),split_cost(r)),
        if_running(S.left(r),plus(step,measured(M.Loop{h},y,k)))))
