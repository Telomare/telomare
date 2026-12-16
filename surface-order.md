# Can a library promise short circuiting?

Design experiment, 2026-12-15. This follows [the field use study](surface-field-use.md).
The command-line language is unchanged.

**Keep ordinary equations about answers. Let a library opt into a
stronger reading of an equation that also preserves calls to a named
parameter.** The [existing public laws](experiments/surface/modules/Edits.laws)
already contain an excellent specification of short circuiting.

```haskell
law p a b c d . equalEdit p (replace a b) (replace c d) = p a c && p b d
```

As an equation about Booleans, this allows the two tests to run in
either order. No choice of pure, total `p` can distinguish the answers.
Even the promise of at most one call per position permits both orders.

Under the stronger reading, evaluate both sides with the same `p`.
They must return the same Boolean and make the same sequence of
complete calls to `p` on the same ordered arguments. Ordinary evaluation
of `&&` on the right gives the entire specification.

| First answer | Second answer | Calls in order | Result |
|---|---|---|---|
| False | Unasked | `p a c` | False |
| True | False | `p a c`, `p b d` | False |
| True | True | `p a c`, `p b d` | True |

If the first call costs 3 and the second costs 100, a caller that
knows the first fails can budget 3 for callbacks. Knowing only that
the second would fail leaves both 3 and 103 possible. This client
calculation uses the public law alone.

## Two ways to hide the implementation

What counts as *left*? Consider the [ordinary provider](experiments/surface/modules/Direct.surface)
and a [permuted one](experiments/surface/modules/Permuted.surface).

```haskell
replace old new = Replace old new
replace old new = Change new old
```

Each line belongs to a different module. Both export the same
builders and comparison. The study checked all nine public equations
against each pairing with the [ordinary](experiments/surface/syntax/Equality.surface)
and [right-first](experiments/surface/use/RightFirst.surface) libraries.

| Private field layout | Comparison | Value laws | Ordered laws |
|---|---|---|---|
| Original | Left first | Pass | Pass |
| Original | Right first | Pass | Fail |
| Reversed | Left first | Pass | Fail |
| Reversed | Right first | Pass | Pass |

The last row is the interesting one. The two reversals cancel.
Requiring a left-first implementation would needlessly rule it out.
The contract should follow the public arguments of `replace`.

A [third implementation](experiments/surface/modules/Reversed.surface)
also stores `set x` as `Write x x`. Reversing the comparison cannot
rescue its ordered equation for `set`. On a true answer it calls
`p a c` twice. It satisfies all nine value laws and visits each
*private* position at most once. Neither fact entitles a client to
assume one call per *public* position.

## Checking public equations

The [checker](experiments/surface/OrderLaw.hs) reuses the public law
parser and typechecks each equation against the sealed interface.
It then evaluates the provider and the two sides of the law with
distinct opaque values for the field parameters. The [source evaluator](experiments/surface/CallTrace.hs)
evaluates arguments and local values strictly and takes one branch
of a conditional. Only calls to the nominated predicate are recorded.

For each equation, start with an empty table of predicate answers.

1. Run both sides with the same table, answering False for every
   unknown tuple. A difference in calls or results gives a witness.
2. On agreement, find the first call whose tuple has no table entry.
   Check both possible answers to that question by rerunning the
   equation with the extended table.
3. If every call already has an answer in the table, save this path.
   Any completion gives the same execution because it cannot change
   an answer on the path.

Each split covers all completions of the previous table. Repeated
calls remain visible, and a repeated question always receives its
previous answer. For instance, `q x && q x` has two paths. The
putative path where `q x` succeeds and then fails is impossible.

Distinct symbolic fields suffice because the library cannot inspect
them. Giving two fields the same concrete value just requires more
tuples to share answers. A failure with distinct fields is already
a counterexample to a universally quantified promise.

A 16-field conjunction has 17 completed paths, one for each possible
first failure plus success. The checker explores those paths without
enumerating the 65,536 possible answer tables. Other programs can
still have exponentially many paths.

The result exposes an abstract interface, the chosen equations and
their public paths. A provider can promise just the `set` equation.
That leaves `replace` unconstrained. There is no trace value for
a running program to inspect.

## Checking a generic library once

For an ordinary declaration whose field order is public, a library
can instead compare its traversal to a [reference definition](experiments/surface/order/Explicit.surface)
on the structural interface. Here is its product handler.

```haskell
both f g (x,y) (u,v) = if f x u then g y v else False
```

The [equation](experiments/surface/order/Traversal.laws) uses the same
implicit description on each side.

```haskell
law p x y . equal p x y = fromLeft p x y
```

The [field use checker](experiments/surface/FieldUse.hs) already asks
each handler how it behaves for every combination of child answers.
Retain the ordered child calls and the result. Check that both
libraries give identical observations on every row, including every
pair of sum tags. The checker verifies the origin and order of the
arguments to each child before recording the call.

This is a sufficient induction rule. At a field both sides use `p`
directly. Assume corresponding children give the same answers and
traces. The parent requests the same children in the same order,
so replacing each request with its child's trace yields identical
field calls. The parent results agree too. Unit, naming and sum
follow the same rule, with no child available for mismatched tags.

The ordinary `&&` implementation passes, as does [one that reuses a
local answer](experiments/surface/use/Shared.surface). The [strict
version](experiments/surface/order/Strict.surface) computes both tests
before combining them. It visits each child exactly once, in order,
and still fails when the first answer is False. That distinguishes
ordering from stopping.

## Design consequences

I would make the observation explicit at the interface. A library
could publish its ordinary laws and select a few for checking with
calls to `p` preserved. The prototype selects this reading by the
checker it invokes. It adds no language syntax or runtime effects.
A proof about answers alone cannot justify a rewrite where a caller
relies on the stronger promise.

The generic rule covers pointwise equations between two derived
unary predicates or binary comparisons in the finite nonrecursive
fragment. The public rule covers the existing builder equations with
one total predicate. Both describe source evaluation. Neither proves
a charge for the surrounding program or verifies the order of calls
in optimized code.

[When does a callback precondition have to hold?](surface-guarded.md)
shows how to use this promise with a partial predicate. The proof
extends the predicate to a total function and rules out a first
illegal call. It also checks the obligations of building the inputs
even when the comparison skips a field.

## Reproduce

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckOrder.hs
```

The [driver](experiments/surface/CheckOrder.hs) checks structural
equations, sealed providers, conditional callback charges, repeated
questions, rejection of private constructors and the 16-field example.
It prints expected counterexamples before reporting success.
