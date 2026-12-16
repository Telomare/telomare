# Constructing lawful implementations

The [prelude](lib/Prelude.surface) can compute a sum, a product and a
count in a single pass. On `[2,3,4]` the result is `((9,24),3)`. On
the empty list it is `((0,1),0)`.

```haskell
summary = productMonoid (productMonoid addition multiplication) addition
summarize = mapFold summary (\x -> ((x,x),1))
```

The three fields all have type `Nat`. Their operations are independent.
The compiler proves the construction once while the inputs are abstract.
A caller can pass the result to any ordinary client of `Monoid`.

## The introduction rule

Here is a direct spelling of the prelude operation.

```haskell
productMonoid :: Monoid a -> Monoid b -> Monoid (a,b)
productMonoid m n = implementation
  empty = (empty m,empty n)
  combine (x,y) (u,v) = (combine m x u,combine n y v)
```

The signature fixes the input assumptions and the result interface.
Use one top-level definition with distinct named arguments, each an
implementation over an ordinary carrier for this example. A builder can
also take and return implementations over unary constructors.
The block is the function body.
An implementation with no parameters still uses
`implementation name :: Monoid Nat where`.

The [checker](src/Surface/Typed/Interface.hs) requires one definition
for each declared and inherited method. It checks the full method
signatures and verifies totality even when there are no callers. The
[result proof](src/Surface/Typed/Product.hs) substitutes those actual
methods into every law. Only the inputs supply assumptions. The new
implementation cannot assume its own laws.

For example, left identity at the arbitrary input `(x,y)` reduces to

```text
(combine m (empty m) x, combine n (empty n) y) === (x,y)
```

Pair equality gives two scalar goals.

```text
combine m (empty m) x === x
combine n (empty n) y === y
```

Each goal follows from the left identity of its own input. Right
identity and associativity work the same way. The checker follows the
resolved selectors and parent views, so `combine` and `empty` can come
from different parents. Reversing the second operation to `combine n v y`
also passes. It gives the opposite monoid in that coordinate.

A monoid supplied for a whole pair stays opaque, even when its carrier
is a field of a larger product. Its operation need not act componentwise.

| Change | Obligation that fails |
| --- | --- |
| Accept only `UnitalMagma` for either factor | Associativity |
| Promise `CommutativeMonoid` with only one commutative factor | Commutativity in the other coordinate |
| Return the left operand in the second coordinate | Left identity |
| At equal carrier types, use `empty m` with `combine n` | No single witness supplies this identity |
| Substitute one field for another at the same type | The two arbitrary field values are independent |

## What a client sees

The result is an ordinary static implementation. A client can use the
public laws of a fully applied builder on the same named arguments,
including when it imports only the builder.

```haskell
law unit m n p = combine (productMonoid m n) (empty (productMonoid m n)) p === p
```

Changing the order of the arguments to just one occurrence invalidates
that reasoning. [Pair](experiments/surface/construction/Pair.surface)
also proves an equation directly about the two local helper functions.
The checker can reduce local definitions and split their results even
before they are packaged. [Client](experiments/surface/construction/Client.surface)
uses the exported function twice. There is no implicit selection or
runtime dictionary. The usual specialization and storage rules apply.

## Building a record with ordinary libraries

[Statistics](experiments/surface/construction/Statistics.surface) defines
a record with a separate operation for each field. Its `start` and
`merge` helpers interpret the structural description using `derive`.

```haskell
data Statistics a b c = Statistics a b c

statisticsMonoid :: Monoid a -> Monoid b -> Monoid c -> Monoid (Statistics a b c)
statisticsMonoid m n o = implementation
  empty = start m n o
  combine = merge m n o

sample x = Statistics x x x
summarize = mapFold (statisticsMonoid addition multiplication largest) sample
```

The result on `[2,3,4]` is `Statistics 9 24 4`. The compiler opens a
visible, nonrecursive single-constructor description into its payload
and supplies a fresh input for each field. Closed implementations can
use the same representation with numeric and Boolean proofs. An imported
opaque type stays opaque. The library defines the field operations and
their order. The compiler needs no special derivation for monoids.

## Limits

The construction proof handles unconditional carrier equalities. Each
scalar goal may use the laws of one bound implementation. A separate
[client proof](surface-equations.md) may use several. Evaluation
and equation search are bounded. Inspecting opaque arguments, calling
arbitrary imported helpers, or exhausting the proof budget can prevent
a valid construction from checking.

Inequality of pairs is a disjunction. Both `(1,0)` and `(0,1)` are
nonzero, yet their componentwise product is zero. Splitting a nonzero
premise into two nonzero premises would strengthen the assumptions and
could admit a false theorem. The checker rejects guarded, unequal and
predicate obligations in open constructions. Closed implementations
retain their existing checks.

[Constructor interfaces](surface-language.md#interfaces-over-type-constructors)
have separate mapping proofs. [Nested](experiments/surface/construction/Nested.surface)
shows composition of maps and a closed wrapper. The
[composition library](lib/Composition.surface) now generalizes this
to `data Compose f g a = Compose (f (g a))`.

## Specialization and cost

The [driver](experiments/surface/CheckConstruction.hs) measures one
step from state zero on `[2,3,4]` in the Reference model.

| Version | `foldr` parameters | Core nodes | Time | Peak space |
| --- | ---: | ---: | ---: | ---: |
| [Local pair helpers](experiments/surface/construction/Client.surface) | 6 | 641 | 1882 | 39 |
| [Prelude product](experiments/surface/construction/Split.surface) | 2 | 567 | 1757 | 33 |
| [Direct arithmetic](experiments/surface/construction/Direct.surface) | 2 | 567 | 1757 | 33 |

The local helper captures both input implementations. In the prelude,
`combine = zipPairWith (combine m) (combine n)` selects just the binary
operations. Likewise `foldMapWith` forms its callback from `combine m`
and the mapping function, keeping `empty m` outside the loop. For this
program the prelude and direct versions have structurally identical core
terms **and** cost predictors. The driver checks both equalities. The
laws alone give no general guarantee about costs.

Run from the repository root with GHC available.

```sh
runghc -Wno-x-partial -isrc experiments/surface/CheckConstruction.hs
```

The driver checks accepted and rejected constructions with the compiler.
Separately it compares the three product folds and the statistics fold
against independent calculations on all 341 lists of length zero through
four over `[0,1,2,3]`. It also tests eight nested maps.
