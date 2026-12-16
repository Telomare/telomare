# Changing the field type in a generic map

Design experiment, 2026-12-15. This follows [public structural views](surface-views.md).
The command-line language is unchanged.

**Keep one description of the declaration. Let the library use it at
several field types.** The same constructors, in the same order, then
connect the input and output of a map. The checker can infer which
field types must agree from the library's existing equations.

The [ordinary client](experiments/surface/mapping/Ordinary.surface)
has two definitions of interest.

```haskell
fmap = transform (structure Edit)
related = equal (structure Edit)
```

The new checker prints

```haskell
fmap    : (a -> b) -> Edit a -> Edit b
related : (a -> b -> Bool) -> Edit a -> Edit b -> Bool
```

The second result is useful in its own right. The earlier
[equality library](experiments/surface/syntax/Equality.surface)
can compare edits whose fields live in different domains. Given a
relation between numbers and flags, it checks that the edits have the
same alternative and that corresponding fields satisfy the relation.

## 1. Where did the extra freedom come from?

Here is the [transformation library](experiments/surface/views/Transform.surface)
from the previous experiment, unchanged.

```haskell
transform = derive unit both choice named

unit x = x
both f g (x,y) = (f x, g y)
choice f _ (L x) = L (f x)
choice _ g (R y) = R (g y)
named _ f = f
```

Our earlier inference chose `K D = D -> D`. That is a valid use of
these handlers. But in `both`, no expression needs the result of `f`
to have the type of `x`. The result goes straight into a fresh pair.
Try `K A B = A -> B`. Give the two components independent input and
output domains. The four obligations become

```text
unit   : K 1 1
both   : K A B -> K C D -> K (A × C) (B × D)
choice : K A B -> K C D -> K (A + C) (B + D)
named  : Text -> K A B -> K A B
```

For `both` this asks whether `f : A -> B` and `g : C -> D` give a
function from `A × C` to `B × D`. They do. For `choice` the handler
preserves the selected arm. The empty payload has domain `1` at both
ends.

The same rule works with `K A B = A -> B -> Bool`. The product handler
then compares an `A × C` with a `B × D`. It never has to put an `A` in a
position expecting a `B`.

In general, each index receives the same structural operation applied
to its own component domains. At the declaration boundary that gives

```text
K A B -> K (Edit A) (Edit B)
```

Both occurrences of `Edit` refer to the same declaration. A client
cannot supply an unrelated output declaration even if its layout matches.
The description still takes one field operation and visits each position
once in its definition. There is no second description to align at runtime.

## 2. Which occurrences must agree?

The [inference experiment](experiments/surface/IndexedFamily.hs) starts
with the [earlier family inference](surface-inference.md). It tries to
relax only equalities introduced by reusing the single index `D`.

1. Give each occurrence of `D` in the inferred operation a separate
   flexible variable. Keep fixed domains such as `Bool` and `Nat` fixed.
2. Check the handlers provisionally. Use the same vector of variables
   for the left and right components, so a constraint on either side
   can identify two positions. Group positions whose variables unify.
3. Discard all tentative equations. Recheck the handlers from scratch,
   giving each group a fresh rigid domain on the left and another on
   the right. Accept the proposed family only if this check succeeds.

For example, change a single product equation.

```haskell
both f g (x,y) = (f (f x), g y)
```

The inner result is an argument to the outer call. Those two domains
must agree. The [Twice library](experiments/surface/mapping/Twice.surface)
therefore retains `D -> D` and rejects `Nat -> Bool`. An explicit request
for two independent domains fails the rigid check too.

Sharing can be partial. The [three-argument example](experiments/surface/mapping/Triple.surface)
calls `f x a u` and `f a x u`. Its inferred operation is
`A -> A -> B -> Bool`. The first two positions must agree. The third
remains independent.

The final check matters even for apparently simple products. Returning
`(g y, f x)` can pass a test where both component domains coincide.
Checking at independent domains exposes the reversal.

## 3. The same operation through a public view

The [abstract client](experiments/surface/mapping/Client.surface) uses
the conversions from the previous experiment.

```haskell
fmap f x = rebuild (transform (structure View) f (project x))
related p x y = equal (structure View) p (project x) (project y)
```

For `f : Nat -> Bool` the path is

```text
Edit Nat  →  View Nat  →  View Bool  →  Edit Bool
          project      transform      rebuild
```

The conversions are polymorphic. The input determines the instantiation
of `project` and the transformed view determines that of `rebuild`.
The checker keeps the view and the module's abstract domain distinct.

For `positive x = x > 0` the public results include

```haskell
fmap positive (set 3)       = set True
fmap positive (replace 0 3) = replace False True
```

[Reversed](experiments/surface/modules/Reversed.surface) duplicates
the field in `set` and stores the new field first in `replace`. Both
results agree with [Direct](experiments/surface/modules/Direct.surface).

## 4. What has been checked?

Run the [driver](experiments/surface/CheckMapping.hs) from the repository root.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckMapping.hs
```

The driver checks the inferred signatures and evaluates the mapping
equations on symbolic fields for each public builder. It records calls
to arbitrary total functions as ordered prefixes on field origins. It
checks the resulting alternative and arguments, plus the two equations

```haskell
fmap id x = x
fmap g (fmap f x) = fmap (g . f) x
```

The notation above states the laws. The driver supplies identity and
composition symbolically. As a negative control, `fmap f x = Keep`
checks against the proposed mapping type and fails identity on `Set x`.

The [probe](experiments/surface/mapping/Probe.surface) maps naturals to
flags and flags back to naturals. It also relates a numeric edit to a
Boolean edit. The [host](experiments/surface/StudyHosts.hs) runs all
441 pairs of edits over 0 through 3 on the ordinary declaration and on
each of the two abstract providers, for 1,323 pairs in total.

This experiment uses the broader inference rule for the new study.
The earlier studies retain their single-index interfaces. Inference
still requires a successful single-index starting point and handles
first-order operations over the existing finite, nonrecursive data
fragment. It makes no claim to infer arbitrary operation families.

[Proving the functor laws once](surface-functor-laws.md) checks the
four handlers before any declaration is supplied. The two round trips
of a public view then play different roles in transferring identity
and composition to the abstract domain.
