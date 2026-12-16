# Inferring a callback contract from private state

Design experiment, 2026-12-15. In the [measured recursion study](surface-measure.md)
the library author wrote a helper, smaller, to tell a step when it could
call back. We can remove that helper. Here is the entire
[revised library](experiments/surface/ByMeasure.surface).

```haskell
walk rank visit fuel x requires rank x < fuel
walk rank visit (_ : rest) x = visit (walk rank visit rest) x

byMeasure rank visit x = walk rank visit (0 : rank x) x
```

The author still states the invariant of walk. The prototype infers
the following requirement on visit, with X and B arbitrary data domains
and rank a total operation from X to Nat.

```
visit : [x : X, call : {y : X | rank y < rank x} → B] B
```

**A step may rely on what the callback accepts in every private state
consistent with the handoff.** In this example the public interface
mentions the current input x and the future argument y. Neither the
amount of fuel nor the existence of a fuel parameter escapes.

## 1. Where the inequality comes from

Let p = rank x, q = rank y and h be the remaining fuel after the
successor pattern. The step receives x and a partially applied walk.

| What is known | Constraint |
|---|---|
| The driver was called legally | p < h + 1 |
| A future call on y must be legal | q < h |
| What the step may assume about h | p ≤ h |

Suppose p is 3. With nine units remaining, calling on rank 5 would be
safe for that particular invocation. But three remaining units are
also possible. The largest safe argument rank in every case is 2.

For arbitrary p, the precise condition is

```
∀ h : Nat. p ≤ h  ⇒  q < h
```

If q < p, transitivity proves the condition. Conversely, choose h = p.
That choice is legal, including at p = 0, so the condition implies q < p.
The rank-zero callback has an empty input domain. A step may ignore it.

This second direction matters for inference. Requiring q + 2 ≤ p would
also be safe, but it would exclude a step that decreases by exactly one.
Checking the least permitted h establishes that the inferred condition
allows every uniformly safe call in this fragment.

## 2. A rule for passing a callback

At a call to an open definition, give a fresh name y to a future
callback input. Let u be the visible arguments, h the private captures,
G the facts at the call site and P the supplied callback's precondition.
The following is a specification for inference.

```
Allowed(u,y) = ∀ h. G(u,h) ⇒ P(u,h,y)
```

Equivalently, seek a private state satisfying G in which P fails. If
one exists, the step lacks permission for that input. With several
handoffs to the same step, intersect their permissions after renaming
the public binders consistently. For a declared permission D, proving
`G ∧ D ⇒ P` suffices. Preserve D for clients.

The [earlier callback rule](surface-callbacks.md) put an obligation on
a single future argument. Here it belongs to the entire binding of x
and call. Although the example writes `visit call x`, the signature
orders x first to express this dependency. A partial application must
retain the condition until x is bound. Treating call as freely usable
at every X would lose the dependency.

Keep the actual rank binding, including its captures. A different
operation of the same type need not order inputs the same way. Apply
the [scope check](surface-capture.md) after deriving the public
condition. If no usable public formula can be recovered, ask for an
explicit contract and check it. General quantifier elimination would
exceed the intended role of inference.

## 3. What the prototype derives

[The library checker](experiments/surface/CallbackLaw.hs) reads the
parsed wrapper and recursive clause. It checks that the rank, step,
current input and tail keep their respective bindings. It accepts
linear fuel requirements of the form

```
fuel ≥ a · rank x + b       a > 0
```

The pattern consumes d successors, with d > 0. Check the wrapper's
initial fuel against the invariant and prove the pattern covers every
admissible call. At the least legal fuel the remaining condition is

```
a · q + b ≤ a · p + b − d
q + ceiling(d/a) ≤ p
```

The checker calculates this candidate and separately uses the
[linear solver](src/Surface/Linear.hs) to check sufficiency at arbitrary
legal fuel and necessity at the least legal fuel. Only the required
rank difference crosses the module boundary. The tests vary the driver
while preserving the same step interface shape.

| Minimum fuel for rank p | Consumed | Inferred permission | Split step |
|---|---:|---|---|
| p + 1 | 1 | q + 1 ≤ p | Accepted |
| p + 2 | 2 | q + 2 ≤ p | Rejected |
| 2p + 2 | 2 | q + 1 ≤ p | Accepted |

At n = 2 the split step needs to call on 1, which explains the middle
row. A step that subtracts two after checking n ≥ 2 works there. The
first and third drivers yield equal contracts. Neither Euclid nor split
needs to know how the driver represents its bound.

## 4. Checking clients separately

[The client checker](experiments/surface/CheckCallback.hs) receives
the contract and the client's own module. It reads the choice of rank
and step at the use of byMeasure. It has no parameter for walk's body.

* [Euclid](experiments/surface/Measured.surface) selects the second component.
  The earlier zero clause establishes b > 0 in the recursive clause.
  The public remainder bound then proves the call on (b, a mod b).
  Changing the rank to the first component fails.
* [Split](experiments/surface/Split.surface) uses identity. In the branch
  n ≥ 2, both floor(n/2) and n − floor(n/2) lie strictly below n.
  Check each call even if an earlier one succeeded.
* The result of each successful call is a fresh unknown natural in
  these tests. Without a result law, `call (call (n - 1))` fails even
  under n ≥ 1. The inner result might be as large as n.
* Calling twice on n−1 under the same guard is admissible. Resource
  analysis still has to count both calls. An inferred domain by itself
  gives no bound on the number of uses.

## 5. Reproduction and limits

Run from the repository root. The second command also needs the
current compiler at `result/bin/newlang`.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial experiments/surface/CheckCallback.hs
runghc -isrc -iexperiments/surface/structure -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckMeasure.hs
```

The dependent contract pass recognizes one structural handoff, a
natural fuel bound and an entry expression formed from ranks, constants
and addition. It assumes the surrounding open signature for rank and
visit. It rejects changed bindings, incomplete coverage, insufficient
initial fuel and unknown private terms. The client fragment covers
natural inputs and pairs of naturals with natural results. It assumes
the public arithmetic contracts and checks a limited grammar of
patterns, conditionals and applications. It does not verify raw host
input decoding.

The ordinary compiler still specializes the clients. Its existing
exponential fuel warning for the plain split driver remains relevant.
The [lowering experiment](experiments/surface/CheckMeasure.hs) checks
the same split file with and without an explicit rank during lowering.
The experiment here changes the library and the design proposal only.
