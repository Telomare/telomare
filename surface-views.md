# A public structural view for an abstract domain

Design experiment, 2026-12-15. This follows [case analysis through
public builders](surface-cases.md). The command-line language is unchanged.

**Give the public cases their own ordinary structural description.**
A module can publish that description while keeping its representation
private. The same generic libraries then work on ordinary data and on
the public view. No generic library needs to know how the module stores
its values.

Consider two implementations of `set x`. One stores `Set x`. The other
stores `Write x x`. What should a generic field counter report?

```haskell
one x = 1
width x = weight (structure View) one (project x)
```

Both give one. The answer follows from the provider's public choice
of cases. Each offers `set` with one argument.

## 1. The provider's promise

Select `keep`, `set` and `replace` in that order. The earlier case
checker verifies that every valid edit admits exactly one of these
descriptions, with recoverable arguments. The following interface
summarizes what the provider can now offer.

```text
type Edit a
type View a
structure View
project : Edit a -> View a
rebuild : View a -> Edit a
```

The existing public builders remain available. `View a` is the sum
`1 + (a + (a × a))` with the public labels `keep`, `set` and `replace`.
Its three injections are internal to the generated definitions. Using
`v0`, `v1` and `v2` for those injections, both conversions are instances
of the [case operation](surface-cases.md).

```haskell
project = foldEdit v0 v1 v2
rebuild = foldView keep set replace
```

The equations pair each builder with its own alternative, in argument
order. For example,

```haskell
project (replace old new) = v2 old new
rebuild (v2 old new)      = replace old new
```

They imply both round trips.

```haskell
rebuild (project x) = x
project (rebuild v) = v
```

The first ranges over valid edits. The second ranges over **every**
value of the public view. A library can rebuild a view that it computed
itself. It need never reconstruct a private invariant such as the two
matching slots of `Write`.

The [prototype](experiments/surface/PublicView.hs) checks the generated
conversions symbolically. It follows the first round trip for every
generator, including aliases omitted from the view. For each selected
case it also checks both individual equations against the ordinary
declaration on fresh fields. Round trips alone would allow a consistent
swap of the arguments in both directions.

## 2. The library stays ordinary

Here is the entire [weight library](experiments/surface/views/Weight.surface).

```haskell
weight = derive unit both choice named

unit _ = 0
both f g (x,y) = f x + g y
choice f _ (L x) = f x
choice _ g (R y) = g y
named _ f = f
```

An [ordinary client](experiments/surface/views/Ordinary.surface) can
define `width = weight (structure Edit) one`. The [abstract client](experiments/surface/views/Client.surface)
applies the same library to `structure View`. Four more libraries show
why keeping the conversions explicit is useful.

```haskell
leading f x = first (structure View) f (project x)
title f x = label (structure View) f (project x)
same p x y = equal (structure View) p (project x) (project y)
change f x = rebuild (transform (structure View) f (project x))
```

| Library | Inferred family `K D` | What the example checks |
|---|---|---|
| [Weight](experiments/surface/views/Weight.surface) | `D -> Nat` | A repeated private copy contributes once. |
| [First](experiments/surface/views/First.surface) | `D -> Nat` | The first field of `replace old new` is `old`. |
| [Label](experiments/surface/views/Label.surface) | `D -> Text` | The name of the public case is visible. |
| [Equality](experiments/surface/syntax/Equality.surface) | `D -> D -> Bool` | Both operands pass through the same view. |
| [Transform](experiments/surface/views/Transform.surface) | `D -> D` | A computed result returns through `rebuild`. |

The four handlers of the [structural interface](surface-structure.md)
remain sufficient. A description of `View` produces `K (View a)`.
For an arbitrary family `K`, the checker has no general rule equating
this with `K (Edit a)`. Once the library fixes `K`, an ordinary function
can put the conversions in the right places. This is why `same` takes
two projections and `change` uses one conversion in each direction.

## 3. Which distinctions survive?

[Direct](experiments/surface/modules/Direct.surface) and
[Reversed](experiments/surface/modules/Reversed.surface) present the same
public interface. The client checks once and links to either provider.
The [host](experiments/surface/StudyHosts.hs) reads the first public
field as a natural, using zero for an empty alternative. Some results
are shown below.

| Provider | Input | Private value | Label | Width | First |
|---|---|---|---|---|---|
| Direct | `set 3` | `Set 3` | `set` | 1 | 3 |
| Reversed | `set 3` | `Write 3 3` | `set` | 1 | 3 |
| Reversed | `replace 1 3` | `Change 3 1` | `replace` | 2 | 1 |
| Merged, smaller view | `set 3` | `Change 3 3` | `replace` | 2 | 3 |

[Merged](experiments/surface/modules/Merged.surface) is instructive.
Here `set x` and `replace x x` coincide. This provider cannot offer
the three-case view. It can offer `keep` and `replace` alone. In that
interface `set` remains a convenience function. The view always
describes its result as a replacement. This also changes the answer to
`same (==) (set 3) (replace 3 3)`.

The driver checks Merged separately under its generation promise.
It fails the original [comparison laws](surface-laws.md). The smaller
view cannot satisfy a client that depends on those laws. Labels, order
and arities are public commitments even if a particular library ignores
them. The prototype includes all three in interface comparison.

## 4. Reproduction and limits

Run the [driver](experiments/surface/CheckViews.hs) from the repository root.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckViews.hs
```

The core evaluator checks 441 pairs of edits for each of the ordinary
declaration, Direct, Reversed and the smaller Merged view. Each result
includes the width, first field, label, equality and equality after
incrementing the first edit's fields modulo four. The test compares
these against an independent reference on lists of fields.

The front end assigns distinct rigid identities to the two domains.
It rejects applying an operation on `View` directly to an `Edit`,
projecting twice, accessing `Write` or requesting `structure Edit`
through the sealed interface. The study checker also gives the existing
sum injections `L` and `R` their expression types so a library can
reconstruct a sum.

This experiment handles one nonrecursive declaration over one field
domain at a time. The driver supplies the selection and the names
`View`, `project` and `rebuild`. Concrete export syntax remains open.
The conversions can construct intermediate values. The experiment
establishes no allocation or fusion guarantee.

## 5. Can the field type change?

The [previous handwritten map](experiments/surface/cases/Library.surface)
can turn an `Edit Nat` into an `Edit Bool`. Generic `change` has the
narrower signature `(a -> a) -> Edit a -> Edit a`. With `K D = D -> D`,
the checker correctly rejects a field operation of type `Nat -> Bool`.

[Changing the field type in a generic map](surface-mapping.md)
uses one description at several field types. The checker infers
`(a -> b) -> Edit a -> Edit b` from the existing handlers and also
discovers that the comparison library can relate different domains.
