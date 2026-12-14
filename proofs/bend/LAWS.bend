import ./Weights.bend as W
import ./Charges.bend as C
import ./Budget.bend as B
import ./Machine.bend as M
import ./Spec.bend as S

# Spec §6.0. Include zero, improper inputs and arbitrary fuel heads.
law iter_id:
  for +x: S.Tree
  {S.eval(S.Iter{S.Id{}}, x) == S.right(x) : S.Tree}

law iter_zero:
  for +x: S.Tree
  {S.eval(S.Iter{S.Drop{}}, x) == S.keep_if_empty(S.left(x), S.right(x)) : S.Tree}

law zero_test:
  for +p: S.Term
  for +x: S.Tree
  {S.eval(S.test(p), x) == S.keep_if_empty(S.eval(p, x), S.unit()) : S.Tree}

law branch:
  for +p: S.Term
  for +f: S.Term
  for +g: S.Term
  for +x: S.Tree
  {S.eval(S.cond(p, f, g), x) == S.pick(S.eval(p, x), f, g, x) : S.Tree}

law guarded:
  for +n: S.Tree
  for +f: S.Term
  for +s: S.Tree
  {S.eval(S.guarded(f), S.Pair{n, s}) == S.guarded_machine(n, f, s) : S.Tree}

law fusion:
  for +h: S.Term
  for +x: S.Tree
  {S.eval(S.repeat(h), x) == S.resume(S.left(x), h, S.unit(), S.right(x)) : S.Tree}

law lowering:
  for +t: S.Term
  for +x: S.Tree
  {M.run(M.lower(t), x) == S.eval(t, x) : S.Tree}

# Local loop trace, including the body flag on entry.
law trace_result:
  for +n: S.Tree
  for +h: S.Term
  for +c: S.Tree
  for +s: S.Tree
  {B.answer(B.trace(n,h,c,s)) == S.resume(n,h,c,s) : S.Tree}

law fuel_tests:
  for +n: S.Tree
  for +h: S.Term
  for +c: S.Tree
  for +s: S.Tree
  {B.fits(B.tests(B.trace(n,h,c,s)), B.limit(n)) == B.Yes{} : B.Decision}

law width_bound:
  for +fuel: S.Tree
  for +x: S.Tree
  for +d: B.Count
  for p: {C.below(x,C.threshold(d)) == B.Yes{} : B.Decision}
  {B.fits(C.bits(fuel,x),d) == B.Yes{} : B.Decision}

law price_bound:
  for +x: S.Tree
  for +w: S.Tree
  for p: C.covers(x,w)
  {B.fits(C.price(C.Measure{},x,S.Zero{}),C.price(C.Predict{},x,w)) == B.Yes{} : B.Decision}

law reference_bound:
  for +c: M.Code
  for +x: S.Tree
  for +k: C.Metric
  for +w: S.Tree
  for p: C.valid(C.events(c,S.left(x),x),w)
  {B.fits(C.charge(c,x,k,C.Measure{},S.Zero{}),C.charge(c,x,k,C.Predict{},w)) == B.Yes{} : B.Decision}

law schedule_valid:
  for +e: C.Events
  C.valid(e,C.schedule(e))

law conservative_bound:
  for +c: M.Code
  for +x: S.Tree
  for +k: C.Metric
  {B.fits(C.charge(c,x,k,C.Measure{},S.Zero{}),C.bound(c,x,k)) == B.Yes{} : B.Decision}

law loop_charges:
  for +h: M.Code
  for +n: S.Tree
  for +s: S.Tree
  for +k: C.Metric
  {C.measured(M.Loop{h},S.Pair{n,s},k) == C.transition(h,n,s,k) : B.Count}

# Spec §11.1. The frame spine itself is sufficient ascent fuel.
law ascent:
  for +frames: S.Tree
  for +k: S.Term
  for +answer: S.Tree
  {S.eval(S.ascent(k), S.Pair{frames, answer}) == S.unwind(frames, k, answer) : S.Tree}

# Merging masks agrees with combining their counts at any position.
law path_weight:
  for +mode: W.Mode
  for +a: W.Mask
  for +b: W.Mask
  for +p: W.Path
  {W.weight(W.merge(mode,a,b),p) == W.join(mode,W.weight(a,p),W.weight(b,p)) : B.Count}
