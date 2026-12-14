import ./Weights.bend as W
import ./Charges.bend as C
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

# Structural order on unary counts.
law reflexive:
  for +a: B.Count
  {B.fits(a,a) == B.Yes{} : B.Decision}

def reflexive(a):
  match a:
    case B.None{}:
      {==}
    case B.Next{x}:
      reflexive(x)

def impossible(-a: B.Count, -b: B.Count, p: C.Void) -> {B.fits(a,b) == B.Yes{} : B.Decision}:
  match p:

def widen(+a: B.Count, +b: B.Count, p: {B.fits(a,b) == B.Yes{} : B.Decision}) -> {B.fits(a,B.Next{b}) == B.Yes{} : B.Decision}:
  match a b:
    case B.None{} y:
      {==}
    case B.Next{x} B.None{}:
      impossible(x,B.None{},C.absurd(p))
    case B.Next{x} B.Next{y}:
      widen(x,y,p)

def add_bounds(+a: B.Count, +b: B.Count, +x: B.Count, +y: B.Count,
    p: {B.fits(a,b) == B.Yes{} : B.Decision},
    q: {B.fits(x,y) == B.Yes{} : B.Decision}) ->
    {B.fits(C.plus(a,x),C.plus(b,y)) == B.Yes{} : B.Decision}:
  match a b:
    case B.None{} B.None{}:
      q
    case B.None{} B.Next{v}:
      widen(x,C.plus(v,y),add_bounds(B.None{},v,x,y,p,q))
    case B.Next{u} B.None{}:
      impossible(C.plus(a,x),y,C.absurd(p))
    case B.Next{u} B.Next{v}:
      add_bounds(u,v,x,y,p,q)

def floor_one(+a: B.Count, +b: B.Count, p: {B.fits(a,b) == B.Yes{} : B.Decision}) ->
    {B.fits(C.positive(a),C.positive(b)) == B.Yes{} : B.Decision}:
  match a b:
    case B.None{} B.None{}:
      {==}
    case B.None{} B.Next{y}:
      {==}
    case B.Next{x} B.None{}:
      impossible(C.positive(a),C.positive(b),C.absurd(p))
    case B.Next{x} B.Next{y}:
      p

law half_bound:
  for +n: B.Count
  for +x: S.Tree
  for p: {C.below(x,C.twice(n)) == B.Yes{} : B.Decision}
  {C.below(C.half(x),n) == B.Yes{} : B.Decision}

def false_below(-x: S.Tree, -n: B.Count, v: C.Void) -> {C.below(x,n) == B.Yes{} : B.Decision}:
  match v:

def half_bound(n,x,p):
  match n x:
    case B.None{} S.Zero{}:
      p
    case B.None{} S.Pair{a,b}:
      false_below(C.half(x),n,C.absurd(p))
    case B.Next{y} S.Zero{}:
      {==}
    case B.Next{y} S.Pair{a,b}:
      match b:
        case S.Zero{}:
          {==}
        case S.Pair{u,v}:
          half_bound(y,v,p)

def no_threshold(+x: S.Tree, p: {C.below(x,B.None{}) == B.Yes{} : B.Decision}) -> C.Void:
  match x:
    case S.Zero{}:
      C.absurd(p)
    case S.Pair{a,b}:
      C.absurd(p)

def L.width_bound(fuel,x,d,p):
  match fuel x:
    case S.Zero{} y:
      {==}
    case S.Pair{a,b} S.Zero{}:
      {==}
    case S.Pair{a,b} S.Pair{u,v}:
      match d:
        case B.None{}:
          impossible(C.bits(fuel,x),d,no_threshold(v,p))
        case B.Next{k}:
          L.width_bound(b,C.half(x),k,half_bound(C.threshold(k),x,p))

def exact_le(num: B.Decision, +width: B.Count, +cap: B.Count,
    p: {B.fits(width,cap) == B.Yes{} : B.Decision}) ->
    {B.fits(C.exact(num,width),cap) == B.Yes{} : B.Decision}:
  match num:
    case B.No{}:
      {==}
    case B.Yes{}:
      p

def L.price_bound(x,w,p):
  match x:
    case S.Zero{}:
      {==}
    case S.Pair{a,b}:
      match a b:
        case S.Pair{u,v} t:
          {==}
        case S.Zero{} S.Zero{}:
          {==}
        case S.Zero{} S.Pair{c,d}:
          match c d:
            case S.Pair{u,v} t:
              {==}
            case S.Zero{} S.Zero{}:
              {==}
            case S.Zero{} S.Pair{u,v}:
              exact_le(C.numeral(x),C.bits(x,x),C.length(w),L.width_bound(x,x,C.length(w),p))

law event_bound:
  for +e: C.Events
  for +k: C.Metric
  for +w: S.Tree
  for p: C.valid(e,w)
  {B.fits(C.total(e,k,C.Measure{},S.Zero{}),C.total(e,k,C.Predict{},w)) == B.Yes{} : B.Decision}

def event_bound(e,k,w,p):
  match e:
    case C.Empty{}:
      {==}
    case C.Tick{}:
      reflexive(C.tick(k))
    case C.Split{x}:
      L.price_bound(C.child(x),w,p)
    case C.Tail{x}:
      match k:
        case C.Time{}:
          floor_one(C.price(C.Measure{},C.child(x),w),C.price(C.Predict{},C.child(x),w),L.price_bound(C.child(x),w,p))
        case C.Allocation{}:
          L.price_bound(C.child(x),w,p)
    case C.Make{x}:
      floor_one(C.price(C.Measure{},x,w),C.price(C.Predict{},x,w),L.price_bound(x,w,p))
    case C.Both{l,r}:
      C.Join{a,b} = p
      add_bounds(C.total(l,k,C.Measure{},S.Zero{}),C.total(l,k,C.Predict{},S.left(w)),
        C.total(r,k,C.Measure{},S.Zero{}),C.total(r,k,C.Predict{},S.right(w)),
        event_bound(l,k,S.left(w),a),event_bound(r,k,S.right(w),b))

def L.reference_bound(c,x,k,w,p):
  event_bound(C.events(c,S.left(x),x),k,w,p)

# Widening a strict threshold by one preserves the inequality.
def raise(+x: S.Tree, +n: B.Count, p: {C.below(x,n) == B.Yes{} : B.Decision}) ->
    {C.below(x,B.Next{n}) == B.Yes{} : B.Decision}:
  match x n:
    case S.Zero{} m:
      {==}
    case S.Pair{a,b} B.None{}:
      false_below(b,n,C.absurd(p))
    case S.Pair{a,b} B.Next{m}:
      raise(b,m,p)

def double_bound(+x: S.Tree, +n: B.Count, p: {C.below(x,n) == B.Yes{} : B.Decision}) ->
    {C.below(x,C.twice(n)) == B.Yes{} : B.Decision}:
  match x n:
    case S.Zero{} B.None{}:
      p
    case S.Zero{} B.Next{m}:
      {==}
    case S.Pair{a,b} B.None{}:
      p
    case S.Pair{a,b} B.Next{m}:
      raise(b,C.twice(m),double_bound(b,m,p))

# A new pair extends the right spine by one. Doubling the threshold
# keeps a strict bound even if that increment reaches the old threshold.
def extend(+n: B.Count, +a: S.Tree, +x: S.Tree, p: {C.below(x,n) == B.Yes{} : B.Decision}) ->
    {C.below(S.Pair{a,x},C.twice(n)) == B.Yes{} : B.Decision}:
  match n:
    case B.None{}:
      false_below(S.Pair{a,x},n,no_threshold(x,p))
    case B.Next{m}:
      match a x:
        case u S.Zero{}:
          {==}
        case u S.Pair{v,t}:
          double_bound(t,m,p)

law self_covers:
  for +x: S.Tree
  C.covers(x,x)

def self_covers(x):
  match x:
    case S.Zero{}:
      {==}
    case S.Pair{a,b}:
      extend(C.threshold(C.length(b)),a,b,self_covers(b))

def L.schedule_valid(e):
  match e:
    case C.Empty{}:
      C.Trivial{}
    case C.Tick{}:
      C.Trivial{}
    case C.Split{x}:
      self_covers(C.child(x))
    case C.Tail{x}:
      self_covers(C.child(x))
    case C.Make{x}:
      self_covers(x)
    case C.Both{l,r}:
      C.Join{L.schedule_valid(l),L.schedule_valid(r)}

def L.conservative_bound(c,x,k):
  +e = C.events(c,S.left(x),x)
  L.reference_bound(c,x,k,C.schedule(e),L.schedule_valid(e))

law split_charge:
  for +x: S.Tree
  {C.price(C.Measure{},C.child(x),S.Zero{}) == C.split_cost(x) : B.Count}

def split_charge(x):
  match x:
    case S.Zero{}:
      {==}
    case S.Pair{a,b}:
      match a:
        case S.Zero{}:
          {==}
        case S.Pair{u,v}:
          {==}

law running:
  for +flag: S.Tree
  for +e: C.Events
  for +k: C.Metric
  {C.total(C.continue_if(flag,e),k,C.Measure{},S.Zero{})
    == C.if_running(flag,C.total(e,k,C.Measure{},S.Zero{})) : B.Count}

def running(flag,e,k):
  match flag:
    case S.Zero{}:
      {==}
    case S.Pair{u,v}:
      {==}

def free_split(+k: C.Metric, +rest: B.Count) -> {C.plus(C.plus(C.tick(k),B.None{}),rest) == C.plus(C.tick(k),rest) : B.Count}:
  match k:
    case C.Time{}:
      {==}
    case C.Allocation{}:
      {==}

def L.loop_charges(h,n,s,k):
  match n:
    case S.Zero{}:
      {==}
    case S.Pair{a,b}:
      +r = M.run(h,s)
      +y = {S.Pair{b,S.right(r)} : S.Tree}
      +e = {C.Both{C.Both{C.Tail{n},C.Make{y}},C.events(M.Loop{h},b,y)} : C.Events}
      %split_charge(r) :
        {C.measured(M.Loop{h},S.Pair{n,s},k) ==
         C.plus(C.tick(k),C.plus(C.plus(C.measured(h,s,k),_),
           C.if_running(S.left(r),C.plus(C.plus(C.tail(k,C.split_cost(n)),
             C.positive(C.exact(C.numeral(y),C.bits(y,y)))),C.measured(M.Loop{h},y,k))))) : B.Count}
      %split_charge(n) :
        {C.measured(M.Loop{h},S.Pair{n,s},k) ==
         C.plus(C.tick(k),C.plus(C.plus(C.measured(h,s,k),C.price(C.Measure{},C.child(r),S.Zero{})),
           C.if_running(S.left(r),C.plus(C.plus(C.tail(k,_),
             C.positive(C.exact(C.numeral(y),C.bits(y,y)))),C.measured(M.Loop{h},y,k))))) : B.Count}
      %running(S.left(r),e,k) :
        {C.measured(M.Loop{h},S.Pair{n,s},k) ==
         C.plus(C.tick(k),C.plus(C.plus(C.measured(h,s,k),C.price(C.Measure{},C.child(r),S.Zero{})),_)) : B.Count}
      free_split(k,C.plus(C.plus(C.measured(h,s,k),C.price(C.Measure{},C.child(r),S.Zero{})),
        C.total(C.continue_if(S.left(r),e),k,C.Measure{},S.Zero{})))

def L.ascent(frames, k, answer):
  match frames:
    case S.Zero{}:
      {==}
    case S.Pair{saved, rest}:
      L.ascent(rest, k, S.eval(k, S.Pair{saved, answer}))

def L.path_weight(mode,a,b,p):
  match a b:
    case W.All{x} W.All{y}:
      {==}
    case W.All{x} W.Node{y,l,r}:
      match p:
        case W.Here{}:
          {==}
        case W.Left{q}:
          L.path_weight(mode,W.All{x},l,q)
        case W.Right{q}:
          L.path_weight(mode,W.All{x},r,q)
    case W.Node{x,l,r} W.All{y}:
      match p:
        case W.Here{}:
          {==}
        case W.Left{q}:
          L.path_weight(mode,l,W.All{y},q)
        case W.Right{q}:
          L.path_weight(mode,r,W.All{y},q)
    case W.Node{x,l,r} W.Node{y,u,v}:
      match p:
        case W.Here{}:
          {==}
        case W.Left{q}:
          L.path_weight(mode,l,u,q)
        case W.Right{q}:
          L.path_weight(mode,r,v,q)
