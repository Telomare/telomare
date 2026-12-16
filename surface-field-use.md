# How many times may a library call me?

Design experiment, 2026-12-15. This follows [the fusion experiment](surface-fusion.md).
The command-line language is unchanged.

**Let a library promise at most one call per public field position.**
Check the promise once, with the fields opaque. A caller can then bound
how much of its own work the library can request, even if the library
knows nothing about the cost of that work.

Consider two implementations of the product case of a comparison.

```haskell
both f g (x,y) (u,v) = f x u && g y v
both f g (x,y) (u,v) = f x u && f x u && g y v
```

For total, pure comparisons they give the same answer. The second
implementation can charge a caller twice for the left field. The
[existing equation checker](experiments/surface/Symbolic.hs) quite
properly collapses repeated tests. We need a different observation
to justify a promise about calls.

## What the promise means

Count completed applications of the supplied field operation during
one invocation of the derived operation. A position is a path through
the public description. With `Replace x x` there are two positions,
even when both occurrences refer to the same value. In a binary
comparison, each call must take the two fields at the same path, in
operand order. Different alternatives have no common position there.

* **At most once** allows the operation to skip any position.
* **Exactly once** requires a call at every available position.
  A map must also preserve tags and put each result back in its
  original position.

These are optional facts about an operation. Variables remain freely
reusable. In particular, the following distinctions are observable
under the study's strict evaluation of arguments and local values.

| Product body | What happens |
|---|---|
| [`if f x u then g y v else g y v`](experiments/surface/use/Branches.surface) | Each child runs once. Only one branch runs. |
| [`let a = f x u in a && a && g y v`](experiments/surface/use/Shared.surface) | Reading `a` again costs no call. The right child may be skipped. |
| [`let h = f in f x u && h x u && g y v`](experiments/surface/use/Alias.surface) | A true first answer reaches the same child twice. |
| [`let unused = f x in (f x, g y)`](experiments/surface/use/Discard.surface) | The source map evaluates `f x` twice, even though only one result survives. |

Counting occurrences in the source would get the first example wrong.
Counting only the calls needed to explain the result would miss the last.

## Checking a library without a declaration

The [checker](experiments/surface/FieldUse.hs) starts with the existing
[family check](experiments/surface/IndexedFamily.hs). The two product
components are independently abstract, as are the two operands of a
comparison. A handler cannot inspect a field or synthesize another one.
The label is opaque in this fragment too.

The [trace evaluator](experiments/surface/CallTrace.hs) applies the
actual `derive` binding to a description that selects one handler.
It supplies a distinct opaque value for every component and operand.
An abstract child checks that it received its own inputs in order,
records its position and returns an opaque mapped result or a Boolean.
For predicates we try both answers independently for each child.
This covers even combinations that a particular caller could never
produce. The first repeated call already violates the promise, so
there is no need to guess its next answer.

| Description | Available child calls |
|---|---|
| Unit | None |
| Field | The supplied operation itself, used once by construction |
| Product | Left and right, independently |
| Sum | The selected arm when all tags agree, otherwise none |
| Named | The operation on the payload |

For a binary comparison the checker tries `LL`, `LR`, `RL` and `RR`.
It rejects uncovered cases. For every path it checks that the call
list contains no duplicate and uses only available children. If every
list also exhausts the available children, it can report the stronger
promise. A failure can identify the responsible branch. For example,
[one bad path](experiments/surface/use/OnePath.surface) yields
`both L=False R=True  calls R twice`.

**Why this composes.** At a field the claim follows directly. At a
product, replace each child call by its own trace, prefixing each
position with the corresponding side. The two sets of positions are
disjoint and each trace occurs at most once. A sum admits at most one
arm and a name passes through only its payload. Unit contributes no
calls. This proves the bound by induction on every finite description
in the fragment. If every available child is required, the same
argument gives exact coverage.

The conclusion is deliberately narrow. [FirstOnly](experiments/surface/induction/FirstOnly.surface)
meets the upper bound while ignoring the right side of every product.
[Biased](experiments/surface/induction/Biased.surface) meets it while
disagreeing with symmetry. A caller that needs a law must still ask for it.

## What fusion buys

Return to the [first comparison equation](experiments/surface/induction/Relations.laws).

```haskell
equal p (transform f x) (transform g y) = equal (through p f g) x y
through p f g a b = p (f a) (g b)
```

The experimental `comparisonFusion` rule checks this particular
orientation. It checks the value equation by induction, checks the
map and comparison on the same library bodies, and verifies the
[adapter](experiments/surface/induction/Helpers.surface) on four
independent field domains. The adapter must apply each map once to
the corresponding input, call `p` once on those results and forward
its answer for both possible answers.

Let `x` and `y` have `m` and `n` public fields. Suppose the eager
comparison visits `k` positions. The maps preserve every structural
choice. At each visited position the fused adapter supplies the same
arguments to `p` and returns the same answer. Consequently the same
comparison takes the same branches in both versions. Induction gives
the same ordered sequence of predicate calls, and the use bound gives
`k ≤ min(m,n)`.

| Completed calls | `f` | `g` | `p` |
|---|---:|---:|---:|
| Eager | m | n | k |
| Fused | k | k | k |

There is a stronger observation here. Each fused map call corresponds
to a distinct eager call on the **same input in the same role**.
So the sum of any fixed nonnegative charges for individual calls
cannot increase, even if one field costs much more than another.
No natural-number inputs or caller cost functions entered the check.

The comparison and the adapter can each introduce extra calls, even
when the map itself is exact.

* With [repeated comparison](experiments/surface/fusion/Repeat.surface)
  and two matching `Replace` values, each eager map runs twice.
  Each fused map runs three times.
* With [a wasteful adapter](experiments/surface/use/RepeatHelper.surface)
  and two `Set` values, the ordinary comparison calls its field
  operation once. The adapter computes `f x` again and discards it.
  The fused version calls `f` twice.

Both value equations pass. Both applications of the stronger rule fail.
The second example counts source evaluations. A later optimizer might
eliminate the discarded work.

## What remains open

The result assumes pure, total callbacks and counts full applications
at the source level. It covers finite nonrecursive descriptions,
a shape-preserving map, unary predicates and binary comparisons on
independent domains. The fusion rule uses the narrower conjunction
and helper fragment of the [induction study](surface-induction.md).
It makes no claim about private representation conversions, partial
applications, allocation, shared work inside callbacks or peak space.
The [caller checks](surface-fusion.md) still apply, including the
preconditions of the original program.

I would infer the bound and let the library choose whether to promise
it in its interface. A library promising only an upper bound could
replace a comparison that visits every field with one that short
circuits. A client requiring exact coverage would have to ask for it.
The prototype checks these facts directly and adds no surface syntax.

A separate question concerns **which positions get visited**. On two
`Replace` values with a failing first field and a passing second field,
the ordinary comparison visits just the first. A [right-first comparison](experiments/surface/use/RightFirst.surface)
visits the second and then the first. Both pass the same fusion rule.
[Can a library promise short circuiting?](surface-order.md) checks
the order of calls as well as their answers. A provider can guarantee
the public order even when it stores the fields in reverse.

## Reproduce

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckFieldUse.hs
```

The [driver](experiments/surface/CheckFieldUse.hs) checks the libraries
independently of any declaration. It also runs the instantiated sides
of the equation through the trace evaluator on nine examples, including
equal field values at separate positions, different constructors and
a five-field product that stops at the third field.
