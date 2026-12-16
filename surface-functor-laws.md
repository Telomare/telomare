# Proving the functor laws once

Design experiment, 2026-12-15. This follows [type-changing maps](surface-mapping.md).
The command-line language is unchanged.

**The library can prove the mapping equations before it knows any
declaration.** A client can then inherit identity and composition
through the declaration's structural description. For an abstract
module, the two round trips of its [public view](surface-views.md)
each discharge a different part of the proof.

The [ordinary client](experiments/surface/functor/Plain.surface) writes

```haskell
fmap = transform (structure Edit)
```

The [abstract client](experiments/surface/functor/Via.surface) writes

```haskell
onView = transform (structure View)
fmap f x = rebuild (onView f (project x))
```

Both get the same two laws, for arbitrary total functions of the
indicated domains and all valid inputs.

```haskell
fmap id x        = x
fmap (g . f) x   = fmap g (fmap f x)
```

Here `f : A -> B` and `g : B -> C`. Composition is mathematical
notation in this study. There is no new surface syntax.

## 1. What must the library prove?

The previous experiment checked these laws by evaluating each builder
on fresh fields. Look instead at the ways a description can grow.
A product combines two pieces of structure. To check the product
handler, assume the pieces already have mapping operations. Give those
operations independent abstract inputs and outputs.

The [checker](experiments/surface/FunctorLaw.hs) first verifies the
[independent domain signature](experiments/surface/IndexedFamily.hs)
`K A B = A -> B`. It then runs the actual
[Transform binding](experiments/surface/views/Transform.surface)
against descriptions that select one handler at a time. These are
the five equations it checks.

```haskell
unit ()                  = ()
both p q (x,y)           = (p x, q y)
choice p q (L x)         = L (p x)
choice p q (R y)         = R (q y)
named label p x          = p x
```

Here `p` and `q` act on whole substructures. The label is opaque.
The symbolic inputs `x` and `y` and results `p x` and `q y` are
distinct symbols. A successful check works under any substitution,
including ones where actual results coincide. The sum requires two
checks because either arm can reach the handler.

The [incomplete library](experiments/surface/functor/Incomplete.surface)
illustrates what the symbolic check adds. Remove the right-hand sum
clause. The study's type inference still infers the mapping signature.
The equation check reports

```text
choice R  uncovered argument to choice
```

An earlier test on a single-constructor declaration could easily miss
this. Checking at the library boundary catches it even with no clients.

## 2. Why those equations suffice

Write `M_P f` for the mapping operation obtained by interpreting
description `P` with field function `f`. Induct on the finite description.
At a field, `M_field f = f`, so both laws reduce to ordinary function
application. At unit there is only one value.

For a product, identity follows by applying the two smaller identity
laws to the two components. For composition, expand the product equation
twice and use the smaller composition laws.

```text
M_(P × Q) g (M_(P × Q) f (x,y))
  = (M_P g (M_P f x), M_Q g (M_Q f y))
  = (M_P (g . f) x, M_Q (g . f) y)
  = M_(P × Q) (g . f) (x,y)
```

For a sum, the selected tag survives each mapping. The equation for
that arm reduces both obligations to those of its payload. A label
forwards the payload operation unchanged. These exhaust the descriptions
built by the current [declaration elaborator](experiments/surface/SyntaxStudy.hs).

This induction is the justification for the checker's two rewrite
rules. It checks a sufficient set of local equations. It does not
attempt to discover every possible lawful implementation of `fmap`.

## 3. What happens at an abstract boundary?

Write `P` for `project`, `R` for `rebuild` and `M` for the already
verified map on the view. Their field types follow the argument. The
public operation is `F f x = R (M f (P x))`.

Identity needs the round trip starting at a valid abstract value.

```text
F id x = R (M id (P x))
       = R (P x)
       = x
```

Composition uses the opposite round trip at the intermediate field
domain `B`.

```text
F g (F f x)
  = R (M g (P (R (M f (P x)))))
  = R (M g (M f (P x)))
  = R (M (g . f) (P x))
  = F (g . f) x
```

The crucial intermediate value is `M f (P x)`. Knowing only that every
original edit survives conversion gives no direct rule for simplifying
`P (R v)` here. The [view checker](experiments/surface/PublicView.hs)
supplies that rule for every view value. The client never needs a
private constructor or a field equality operation.

## 4. Keep the proof attached to the implementation

The library check returns an opaque `Mapping` containing the verified
binding and its signature. The client checker evaluates the actual
lowered client definitions using the two mapping laws. An identity
map disappears. Nested maps combine their field functions in order.
Only a verified view supplies the two conversion rules. The checker
returns the checked modules for execution.

This permits the local alias `onView`. It also prevents a client from
claiming the laws solely on the strength of its type. For example,
`fmap f x = Keep` fits the polymorphic mapping signature. On a symbolic
input its identity result is `Keep`, so the proof fails. A local
definition shadowing the certified operation is rejected too.

## 5. Checks and limits

Run the [driver](experiments/surface/CheckFunctor.hs) from the repository root.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckFunctor.hs
```

The driver certifies Transform once. It uses the result with ordinary
`Edit`, a four-field `Batch` and three abstract providers. Direct and
Reversed share one checked client. Merged uses its smaller two-case
view. Its map laws hold even though it cannot distinguish all the edits
required by the original comparison laws.

Separately, the [host](experiments/surface/StudyHosts.hs) runs the
linked code on 21 edits in each of four configurations. It compares
identity and both forms of composition against independently built
values, using `Nat -> Bool -> Nat` as the sequence of field domains.

The proof covers total operations on the finite nonrecursive descriptions
in this study. It concerns results, with no guarantee about cost or the
number of callback invocations. The prototype implements the induction
rule and the client rewrites in Haskell. Library authors cannot yet
supply those rules themselves.

[Library laws by structural induction](surface-induction.md) takes up
the [library extensibility principle](spec.txt). A library states its
own equations. The checker generates the induction cases from the
description, including for a law involving both mapping and comparison.
