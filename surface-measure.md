# Measured recursion as a library

Design experiment, 2026-12-15. The [structural rule](surface-descent.md)
lets a step decide when to recurse. Tree insertion also needs to keep an
untouched child. Euclid's algorithm needs to call on a computed remainder.

**Recommendation.** Give the structural step a one-way operation for
recovering a child's ordinary value. Let the step use the function's
contract at each justified child call. With those two provisions, a
library can derive recursion on any total natural-valued rank. Keep the
rank available to the compiler for resource prediction.

## 1. Retaining a subtree

In [tree insertion](examples/tree.surface), both branches of the inner
conditional rebuild the parent. Only one branch of the tree changes.

```haskell
insert x (Node l v r) =
  if x < v then Node (insert x l) v r else Node l v (insert x r)
```

Write T for Tree Nat. When checking the Node clause, the step has

```
l, r     : C
original : C → T
call     : C × Nat → T
```

In a position demanding an ordinary tree, use `original r` or
`original l`. In a recursive position, retain the child itself.
The [executable step](experiments/surface/Insertion.surface) makes this
distinction explicit.

```haskell
place original call (R (l,(v,r))) x =
  if x < v then Node (call l x) v (original r)
           else Node (original l) v (call r x)
```

The driver binds original to identity after checking the step. Recovering
a sibling requires no traversal. The name C still denotes only children
of this invocation. Neither a rebuilt parent nor the result of original
can be supplied to call as a C. Reusing the original binding l is fine.
There is no restriction on how often a child can be used.

For direct equations, preserve the binding's identity through elaboration.
Insert original when the expected domain demands T. Prematurely replacing
every child with an ordinary tree would lose the evidence needed for
recursive calls. The same [driver](experiments/surface/TreeLayer.surface)
serves equality, whose step ignores original.

## 2. Putting a contract on the structural step

Suppose f takes a structural input t and a parameter p. It requires
A(t,p) and promises Q(t,p,result). Check one layer with fresh C and
`original : C → T`. Within that step use the following substitutions.

```
current = roll (mapF original layer)
assume  A(current, p)

call (c,q) requires A(original c, q)
           ensures  Q(original c, q, result)

prove   Q(current, p, body)
```

The first line names the matched input in a proof. There is no need to
reconstruct it at runtime or compare two values of T. Induction on t
gives the contract for each proper child at every admissible q. A call
must meet its precondition before using its postcondition. Scope checking
keeps C and call local.

This is enough to relate a changing parameter to the current child.
That relationship is what the following construction needs.

## 3. A measured call is a callback with a precondition

Take a domain X of admissible inputs, a result domain B and a total
`rank : X → Nat`. Check the step under this open signature.

```
visit : [x : X, call : {y : X | rank y < rank x} → B] B
byMeasure rank visit : X → B
```

Writing x first makes the dependency visible. The executable example
curries call first. The public interface contains no fuel, and the step
cannot inspect how much remains. The [callback study](experiments/surface/CheckCallback.hs)
uses this structural driver.

```haskell
walk rank visit fuel x requires rank x < fuel
walk rank visit (_ : rest) x = visit (walk rank visit rest) x

byMeasure rank visit x = walk rank visit (0 : rank x) x
```

In the old encoding, prefixing zero to a numeral is successor. Read
`(_ : rest)` as Succ rest. In the structural calculus rest is a child,
and its ordinary value is obtained by original.

1. Start at `rank x + 1`. The invariant `rank x < fuel` holds, even at
   rank zero. It rules out the missing zero-fuel clause.
2. In the successor case the invariant gives `rank x ≤ original rest`.
   By structural induction, calling on rest is valid for any y with
   `rank y < original rest`.
3. The step's stronger requirement `rank y < rank x` implies exactly
   the condition needed in step 2. This is the [callback rule](surface-callbacks.md)
   applied to a precondition that depends on the current input.

The first version used an adapter to make this restriction explicit.

```haskell
smaller rank parent next y requires rank y < rank parent
smaller rank parent next y = next y
```

The [dependent callback study](surface-dependent-callbacks.md) shows
why the checker can recover this restriction without the adapter. For instance,
if fuel is 10 and the current rank is 3, another input of rank 3 would
fit the remaining fuel. It would violate the promised strict decrease.
At rank zero the step must obtain a result without calling back.

Induction on the rank now shows that every starting fuel above the
current rank yields the same result. At rank zero the callback domain
is empty. At higher ranks, all permitted callback results agree by
induction, so a total step with access only to that interface returns
the same result. This justifies the usual recursive equation regardless
of how many ranks an individual call skips.

The rank must be available before entering the recursion. Its computation
cannot depend on the function being defined, even through another
definition. An unrestricted fixed point remains outside the calculus.

## 4. What the programmer writes

For [Euclid's algorithm](examples/gcd.surface), try the ordinary equations.

```haskell
gcd a 0 = a
gcd a b = gcd b (a mod b)
```

On natural inputs the second clause implies b > 0. The primitive remainder
bound gives r < b, as checked by [remainderBound](lib/Prelude.surface). Taking the second
argument as rank makes (b,r) an admissible next input. The first argument
can grow, for instance on (1,2). No algebraic property of gcd is needed
to prove termination. The [library client](experiments/surface/Measured.surface)
packages the two arguments as a pair.

I would try structural descent first, then the finitely many projections
onto natural parameters. Check each candidate across all recursive calls
using the definition's interface. Keep an explicit `decreasing` clause
for a computed rank or to select a particular valid bound. A choice
between valid ranks affects costs, so the compiler should report which
one it selected. The experiment replaces the example's measure with
each projection in turn. Only the second passes.

## 5. A depth bound can lose a work bound

A rank m bounds a chain by m+1 invocations. A step may also make several
calls on one path. The [split example](test/cases/ok_split.surface) uses

```haskell
if n < 2 then n else call (n / 2) + call (n - n / 2)
```

Each child rank is smaller, and their sum is n. In the original structural
experiment, both calls use the same tail of the fuel numeral. The structural
checker sees overlapping paths. Adding `decreasing rank x` to walk in
the experiment recovers the sum proof without changing a single client.

| Implementation | Fuel classification under spec §11 |
|---|---|
| Direct split, decreasing n | Linear |
| Split via structural walk | Exponential fallback |
| Same walk, also decreasing rank x | Linear |
| Same ranked walk, two calls on n−1 | Exponential fallback |

The [typed driver](experiments/surface/ByMeasure.surface) now expresses
the rank directly.

```haskell
byMeasure rank visit x decreasing rank x
byMeasure rank visit x = visit (byMeasure rank visit) x
```

Both the direct and library splits keep the linear bound. The two
calls on n−1 still require the exponential fallback.

These are upper bounds on invocations, before accounting for machine
transitions and the work within each invocation. The last example
really does repeat work. Keep the [existing fuel checks](proofs/termination-and-fuel.md),
including their finite bound on direct calls after specialization.
Propagate the rank when lowering measured equations. The structural
driver establishes expressivity. Direct lowering can avoid a second
fuel representation and preserve useful arithmetic facts.

## 6. Executable checks and limits

Run from the repository root with the compiler at `result/bin/newlang`.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial experiments/surface/Infer.hs
runghc -isrc -iexperiments/surface/structure -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckMeasure.hs
```

* [The step checker](experiments/surface/Descent.hs) checks place with
  a rigid child domain and supplied constructor signatures. It rejects
  recursion on a rebuilt parent and on a child after forgetting its origin.
* [The harness](experiments/surface/CheckMeasure.hs) checks the arithmetic
  obligations above with arbitrary natural ranks using the existing
  linear solver. It also checks nondecreasing calls, a circular promise
  and a cyclic measure dependency. Both backends agreed with an independent
  gcd on all 1,024 pairs over 0 through 31, for both implementations.
* The core evaluator compared the full saved tree and reported size
  with an independent insertion on 49 trees and three keys each, for
  both programs. It also checked initialization and invalid input.
  Comparing sizes alone would miss a misplaced duplicate.
* On (12,18) the direct gcd used 1,900 reference time units and the
  library used 1,991. On (89,144) the figures were 19,357 and 19,550.
  These measurements include the respective step wrappers.
* The branching probes use the host's natural input size as n. On
  numerals the size equals the input. A second host takes raw input,
  validates it and supplies the same numeral to the repeated n−1 example.
  Both hosts produce zero at zero and 2^(n−1) for inputs 1 through 5.
  The second host also rejects a non-numeral tree with result zero.

### Why normalize the input?

The second host in [CheckMeasure.hs](experiments/surface/CheckMeasure.hs)
uses this expression.

```haskell
step (_, (s,n)) = (s, if Nat n then byMeasure id visit (0 + n) else 0)
```

In the original experiment, passing n directly on the True branch timed out in the proof phase
both with and without the explicit rank. The [symbolic evaluator](src/Surface/Prove.hs)
can implement subtraction of one from an unknown tree by exposing its
tail. Here the same tree is the remaining fuel. Learning its outer
constructor permits another unfolding of walk. A diagnostic run with
the unfolding budget reduced to ten used all ten on alternating walk
and Nat calls. The size-based host needed neither unfolding.

On the successful branch, `0 + n` equals n. It gives the prover a symbolic
numeral, so subtraction can use arithmetic without revealing another
constructor. Normalizing an arbitrary tree can lose information, and
the extra addition can change costs.

The compiler now tracks known constructors during symbolic unfolding.
When a recursive call rebuilds the same amount of known structure around
unknown data, the prover can summarize the call. The regression test
checks the direct input alongside the normalized input and the size
argument. All three retain the exponential fuel bound.

The working compiler checks specialized instances. The separate callback
prototype checks the driver once for a restricted class of invariants.
General inference of dependent callback contracts remains design work.
