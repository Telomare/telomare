# Structural recursion with a changing argument

Design experiment, 2026-12-15. This returns to the [two folds for
equality](surface-binding.md). Here is how I would like to write the
operation, with eq supplied by the caller.

```haskell
equal eq Leaf Leaf = True
equal eq (Node l x r) (Node m y s) =
  eq x y && equal eq l m && equal eq r s
equal eq _ _ = False
```

A disagreement at x should settle the answer immediately. The two-fold
version first counts every constructor of the first tree. A strict fold
that computes both child results before calling its step also misses the
opportunity to stop.

**Recommendation.** Let ordinary recursive equations elaborate to one
structural rule. Give the step a local operation for descending on a
child. Let it decide whether to use that operation and what other data
to pass. Recover the familiar fold as a library definition.

## 1. An abstract domain for children

Take a visible finite inductive domain T = μR.F from
[the calculus](surface-calculus.md). Let P collect any changing data
arguments and B be the result. Fix both outside the step. The step
is an open definition with the following requirements.

```
visit : [C domain, call : C × P → B] F(C) × P → B

descend visit : T × P → B
descend visit (roll layer, p) =
  visit [C = T, call = descend visit] (layer, p)
```

The equation describes one runtime unfolding. Check visit **before**
making those substitutions. C is fresh and rigid. The checker uses
the [same scope rule](surface-capture.md) as for a private domain,
including the check on outer unknowns. The operation call is statically
bound code. Its arguments and results are data.

For equality P is the partner tree and B is Bool. After matching two
nodes, the local context reads

```
l, r : C         m, s : Tree A       x, y : A
call : C × Tree A → Bool
```

The body becomes `eq x y && call l m && call r s`. The recursive
function name in the source resolves to call here. The constant
operation eq remains a capture. No programmer annotation for C is
needed. Calling on the partner, a captured root or a newly built tree
fails because none has domain C. A step may increase a counter in P on
every descent. The type of P stays fixed.

**Termination.** At each invocation, interpret C as the occurrences of
immediate children of that particular input. The only initial values of
C come from the recursive positions in the layer. A total polymorphic
helper can select or duplicate them. It cannot manufacture a new one.
On a constructor without children, C can be empty. For each child and
every admissible new parameter, assume the result by induction on the
first input. This supplies call and hence justifies the step. Establish
each call's precondition before using its postcondition. A contract that
mentions the underlying child can use its correspondence to the matched
subtree in this proof.

This argument assumes the total, opaque fragment of the calculus. It
does not grant arbitrary recursive static definitions. The simple step
above also cannot return an untouched child as a T. The [follow-up
experiment](surface-measure.md) adds a one-way observation
`original : C → T` for tree insertion. The shared driver now supplies
it to both steps. Equality ignores this extra argument.

## 2. Recovering the fold

Take P = 1. Given k : F(B) → B, choose the step

```
visit [C, call] (layer, ()) = k (mapF (\c -> call (c, ())) layer)
fold k t = descend visit (t, ())
```

Unfolding once gives precisely the fold equation. A library can still
request just the algebra k. That smaller interface guarantees that the
algebra sees only computed child results. A step with call can skip,
reorder or repeat visits. Prefer the fold interface when clients benefit
from its stronger restriction.

## 3. Can we still derive equality?

Yes. There is a small obstacle. The original description
accepted a family indexed by **one** domain. For a comparison the inferred
family is `K D = D → D → Bool`. But the left layer contains children of
domain C, while the right layer contains ordinary trees of domain T.

Use the sum C + T for the recursive slot. Map the left injection over
recursive positions in the first layer and the right injection over
those in the other. Fields remain untouched. Both layers now inhabit
F(C + T), and the only successful child comparison has exactly the
arguments needed by call.

```haskell
children call (L child) (R partner) = call child partner
children _ _ _ = False

compareLayers eq call left right =
  let a = mapLayer L left
      b = mapLayer R right
  in compareLayer eq agree a b && compareLayer agree (children call) a b
```

Here agree always returns true. The first interpretation checks tags
and fields, ignoring children. The second compares children in declaration
order, ignoring fields. Each examines only one layer. A single pass in
product order would compare the entire left subtree before the root
label of `Node left label right`. The two interpretations put the label
first while preserving the declared structure.

A sum selects matching tags or fails, a product uses short-circuiting
conjunction, and unit succeeds. Induction over the layer therefore gives
the two equations for matching constructors above, followed by induction
on the first tree. This works for any total field comparison. Calling
the result an equivalence requires the corresponding laws on fields.

The [typed program](experiments/surface/Descent.surface) can give the
two recursive slots different domains. It uses `withLayer` to keep the
selected constructor in scope and passes `call` directly to the second
comparison. This removes the need for temporary injections. The erased comparison body contains two self-call
sites and zero pair constructions in this experiment. Stack and fuel
construction occur later.

## 4. Descent and resource bounds

A child can be used twice. Both calls terminate, yet repeated descent
can give exponentially many visits. Keep the [fuel argument](proofs/termination-and-fuel.md)
of spec §11 separate from the child-domain check.

For the initial implementation, allow call directly and through finite
nonrecursive helpers that specialize away. Check the remaining first-order
calls for proper pattern origins. A call hidden inside another runtime
loop needs a separate bound on how often it can execute. The type of
call alone cannot supply that bound. Even a safe selection between two
children may require distributing a call into branches to retain origins.

The compiler finds disjoint left and right paths in derived equality.
A second test calls the left child twice and gets the exponential fuel
warning. An unchanged partner passed as both arguments fails descent.

### Measurements

The [comparison harness](experiments/surface/CheckDescent.hs) compiles
one exact comparison per step on valid inputs, omitting the common
boundary validators. These are reference-model time units for perfect
trees of depth five, with 31 internal nodes and 32 leaves. All labels
are one except for a single zero in the second tree on mismatch rows.
Those rows have identical input sizes.

| Case | Two folds | Direct equations | Derived descent |
|---|---:|---:|---:|
| Root mismatch | 69,074 | 36,816 | 36,842 |
| Leftmost bottom label differs | 70,758 | 38,300 | 39,198 |
| Rightmost bottom label differs | 85,094 | 52,236 | 61,022 |
| Equal | 85,485 | 52,721 | 61,825 |

To check control flow directly, the harness puts failures at recursive
call sites in a separate copy of the erased program. A root mismatch
reaches neither site. A failed left comparison skips the right site.
Equal inputs reach the marked sites in both control tests.

Early exit saves recursive visits. Total time at the root still depends
on input size. The current lowering constructs fuel from a threaded
size bound. At depths one, three and five the derived root mismatch costs
1,320, 7,413 and 36,842 respectively. Derive the predictor from the
chosen lowering. These measurements are exact costs for the tested
steps, with no claim about wall time or general bounds.

## 5. Reproduction and scope

Run from the repository root with the compiler at `result/bin/newlang`.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial experiments/surface/Infer.hs
runghc -Wall -Werror experiments/surface/CheckEquality.hs
runghc -isrc -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckDescent.hs
```

[The prototype](experiments/surface/Descent.hs) checks the comparison
handlers and step from source using the inferred family and a rigid child
domain. The harness supplies the tree layer interface, mapLayer and
withLayer signatures and the association of handlers with the description.
It accepts a growing second argument and rejects a captured root, partner,
field and outer unknown as children. Automatic translation of source
equations and the general induction rule remain proposals.

[Both backends](experiments/surface/CheckEquality.hs) agree with independent
exact and parity expectations on all 2,401 ordered pairs of trees of
depth at most two over {0,1,2}. These runs include boundary validation.
The existing compiler checks descent after specialization.
