import ./Budget.bend as B
import ./Machine.bend as M
import ./Spec.bend as S
import ./LAWS.bend as L

# The induction variable is the fuel, with the seed held fixed.
law identity:
  for +n: S.Tree
  for +s: S.Tree
  {S.eval(S.Iter{S.Id{}}, S.Pair{n, s}) == s : S.Tree}

def identity(n, s):
  match n:
    case S.Zero{}:
      {==}
    case S.Pair{a, b}:
      identity(b, s)

def L.iter_id(x):
  match x:
    case S.Zero{}:
      {==}
    case S.Pair{n, s}:
      identity(n, s)

law absorbing:
  for +n: S.Tree
  {S.eval(S.Iter{S.Drop{}}, S.Pair{n, S.Zero{}}) == S.Zero{} : S.Tree}

def absorbing(n):
  match n:
    case S.Zero{}:
      {==}
    case S.Pair{a, b}:
      absorbing(b)

def L.iter_zero(x):
  match x:
    case S.Zero{}:
      {==}
    case S.Pair{n, s}:
      match n:
        case S.Zero{}:
          {==}
        case S.Pair{a, b}:
          absorbing(b)

def L.zero_test(p, x):
  L.iter_zero(S.Pair{S.eval(p, x), S.unit()})

law select_arm:
  for +c: S.Tree
  for +f: S.Term
  for +g: S.Term
  for +x: S.Tree
  {S.eval(S.arms(f, g), S.Pair{S.keep_if_empty(c, S.unit()), S.Pair{S.unit(), x}})
    == S.pick(c, f, g, x) : S.Tree}

def select_arm(c, f, g, x):
  match c:
    case S.Zero{}:
      {==}
    case S.Pair{a, b}:
      {==}

def reverse(+x: S.Tree, +y: S.Tree, e: {x == y : S.Tree}) -> {y == x : S.Tree}:
  %e : {_ == x : S.Tree}
  {==}

def L.branch(p, f, g, x):
  %reverse(S.eval(S.test(p), x), S.keep_if_empty(S.eval(p, x), S.unit()), L.zero_test(p, x)) :
    {S.eval(S.arms(f, g), S.Pair{_, S.Pair{S.unit(), x}}) == S.pick(S.eval(p, x), f, g, x) : S.Tree}
  select_arm(S.eval(p, x), f, g, x)

# Advance one literal iteration, replacing the derived condition by pick.
law advance:
  for +a: S.Tree
  for +b: S.Tree
  for +f: S.Term
  for +s: S.Tree
  {S.eval(S.guarded(f), S.Pair{S.Pair{a,b},s})
   == S.eval(S.guarded(f), S.Pair{b,S.pick(S.left(s),S.Id{},f,s)}) : S.Tree}

def advance(a,b,f,s):
  %L.branch(S.Fst{}, S.Id{}, f, s) :
    {S.eval(S.guarded(f), S.Pair{S.Pair{a,b},s}) == S.eval(S.guarded(f), S.Pair{b,_}) : S.Tree}
  {==}

law stopped:
  for +n: S.Tree
  for +h: S.Term
  for +s: S.Tree
  {S.resume(n,h,S.Zero{},s) == s : S.Tree}

def stopped(n,h,s):
  match n:
    case S.Zero{}:
      {==}
    case S.Pair{a,b}:
      {==}

def L.guarded(n,f,s):
  match n:
    case S.Zero{}:
      {==}
    case S.Pair{a,b}:
      match s:
        case S.Zero{}:
          %reverse(S.eval(S.guarded(f),S.Pair{n,s}), S.eval(S.guarded(f),S.Pair{b,s}), advance(a,b,f,s)) :
            {_ == s : S.Tree}
          %stopped(b,S.Then{f,S.Both{S.Fst{},S.Id{}}},s) :
            {S.eval(S.guarded(f),S.Pair{b,s}) == _ : S.Tree}
          L.guarded(b,f,s)
        case S.Pair{c,d}:
          match c:
            case S.Zero{}:
              %reverse(S.eval(S.guarded(f),S.Pair{n,s}), S.eval(S.guarded(f),S.Pair{b,s}), advance(a,b,f,s)) :
                {_ == s : S.Tree}
              %stopped(b,S.Then{f,S.Both{S.Fst{},S.Id{}}},s) :
                {S.eval(S.guarded(f),S.Pair{b,s}) == _ : S.Tree}
              L.guarded(b,f,s)
            case S.Pair{u,v}:
              %reverse(S.eval(S.guarded(f),S.Pair{n,s}), S.eval(S.guarded(f),S.Pair{b,S.eval(f,s)}), advance(a,b,f,s)) :
                {_ == S.guarded_machine(n,f,s) : S.Tree}
              L.guarded(b,f,S.eval(f,s))

# The fused machine keeps only the payload. The unfused machine carries
# the whole tagged value. A zero result projects to two zero registers.
law payload:
  for +n: S.Tree
  for +h: S.Term
  for +c: S.Tree
  for +r: S.Tree
  {S.right(S.resume(n,S.Then{S.Then{S.Snd{},h},S.Both{S.Fst{},S.Id{}}},c,r))
    == S.resume(n,h,c,S.right(r)) : S.Tree}

def payload(n,h,c,r):
  match n:
    case S.Zero{}:
      {==}
    case S.Pair{a,b}:
      match c:
        case S.Zero{}:
          {==}
        case S.Pair{u,v}:
          +y = S.eval(h,S.right(r))
          payload(b,h,S.left(y),y)

def L.fusion(h,x):
  +s = {S.Pair{S.unit(),S.right(x)} : S.Tree}
  +f = {S.Then{S.Snd{},h} : S.Term}
  %reverse(S.eval(S.guarded(f),S.Pair{S.left(x),s}), S.guarded_machine(S.left(x),f,s), L.guarded(S.left(x),f,s)) :
    {S.right(_) == S.resume(S.left(x),h,S.unit(),S.right(x)) : S.Tree}
  payload(S.left(x),h,S.unit(),s)

law lowered:
  for +t: S.Term
  for +n: S.Tree
  for +x: S.Tree
  {M.execute(M.lower(t), n, x) == S.run(t, n, x) : S.Tree}

def lowered(t,n,x):
  match t:
    case S.Id{}:
      {==}
    case S.Drop{}:
      {==}
    case S.Fst{}:
      {==}
    case S.Snd{}:
      {==}
    case S.Both{a,b}:
      %lowered(a,n,x) : {M.execute(M.lower(t),n,x) == S.Pair{_,S.run(b,n,x)} : S.Tree}
      %lowered(b,n,x) : {M.execute(M.lower(t),n,x) == S.Pair{M.execute(M.lower(a),n,x),_} : S.Tree}
      {==}
    case S.Then{a,b}:
      %lowered(a,n,x) : {M.execute(M.lower(t),n,x) == S.eval(b,_) : S.Tree}
      +y = M.execute(M.lower(a),n,x)
      lowered(b,S.left(y),y)
    case S.Iter{h}:
      match n:
        case S.Zero{}:
          {==}
        case S.Pair{a,b}:
          +s = S.right(x)
          %lowered(h,S.left(s),s) : {M.execute(M.lower(t),n,x) == S.run(t,b,S.Pair{b,_}) : S.Tree}
          lowered(t,b,S.Pair{b,M.run(M.lower(h),s)})

def L.lowering(t,x):
  lowered(t,S.left(x),x)

def L.trace_result(n,h,c,s):
  match n c:
    case S.Zero{} S.Zero{}:
      {==}
    case S.Zero{} S.Pair{u,v}:
      {==}
    case S.Pair{a,b} S.Zero{}:
      {==}
    case S.Pair{a,b} S.Pair{u,v}:
      +r = S.eval(h,s)
      L.trace_result(b,h,S.left(r),S.right(r))

def L.fuel_tests(n,h,c,s):
  match n c:
    case S.Zero{} S.Zero{}:
      {==}
    case S.Zero{} S.Pair{u,v}:
      {==}
    case S.Pair{a,b} S.Zero{}:
      {==}
    case S.Pair{a,b} S.Pair{u,v}:
      +r = S.eval(h,s)
      L.fuel_tests(b,h,S.left(r),S.right(r))
