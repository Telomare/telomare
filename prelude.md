# The prelude

Every `.tel` module starts with the exports of
[Prelude.tel](lib/Prelude.tel). The compiler embeds the library
and checks it once per process. Run `telomare types lib/Prelude.tel`
to see its inferred types and contracts, or `telomare check lib/Prelude.tel`
to verify a local edit. Rebuild the compiler to embed that edit.

## Choose an operation once

The prelude includes monoids, partial and total orders, and the common
[functional interfaces](functional.md) from `Functor` through `Monad`
and `Traversable`. This example needs no imports.

```haskell
totals collection xs =
  let reduce = foldWith collection
  in (reduce addition xs, reduce multiplication xs)

listTotals = totals listOps [2,3,4]
present = totals maybeOps (Just 7)
missing = totals maybeOps Nothing
```

The results are `(9,24)`, `(7,7)` and `(0,1)`. The two monoids supply
different identities for an empty collection. The inferred type of
`totals` needs only `Foldable f`. A collection can support this operation
without supporting `fmap`. The local `reduce` fixes the collection once
and leaves the monoid open.

To compute both totals in one fold, combine the two choices with
[`productMonoid`](surface-construction.md).

```haskell
bothTotals = mapFold (productMonoid addition multiplication) (\x -> (x,x))
```

`bothTotals [2,3,4]` gives `(9,24)` and `bothTotals []` gives `(0,1)`.
The prelude proves the product laws once for arbitrary monoids.

When the compiler can see a list of at least eight elements, it may
split a `mapFold` into two independent reductions and combine the
left result with the right. Associativity and identity justify the
[split](bench/native/EXPERIMENTS.md#does-regrouping-a-lawful-fold-help).
Element order stays fixed even for noncommutative operations. If you
rely on tight native budgets, regenerate the forecast when rebuilding.

| Everyday call | Explicit choice |
| --- | --- |
| `map f xs` | `fmap listOps f xs` |
| `sum xs` | `foldWith listOps addition xs` |
| `product xs` | `foldWith listOps multiplication xs` |
| `power x n` | `repeatCombine multiplication x n` |
| `min x y` | `least ascending x y` |
| `sortOn key xs` | `sortOnWith ascending key xs` |
| `minimumMaybe xs` | `minimumWith listOps ascending xs` |

These pairs agree on results. The list versions of `sum` and `product`
accumulate from the left. `foldWith` follows the collection's right fold.
`any`, `all`, `find`, `traverseMaybe` and `traverseEither` stop as soon as
they have an answer. Their generic counterparts can visit the entire
collection. `minimumWith` and `maximumWith` return `Nothing` on an empty
input. `sortOnWith` preserves the input order of equal keys.

Use `let` to give an explicit choice a short local name. Importing a
module never selects an implementation. The [order example](examples/surface/Lawful.tel)
imports `OrderInstances` for `descending`. It uses that order alongside
`ascending` in the same expression.

| Available immediately | Optional modules |
| --- | --- |
| `Magma`, `UnitalMagma`, `Semigroup`, `Monoid`, `Commutative`, `CommutativeMonoid`, `addition` and `multiplication` | `Algebra` and `AlgebraInstances` for groups, rings, fields, lattices and matrices |
| `PartialOrder`, `TotalOrder` and `ascending` on naturals | `OrderInstances` for `descending` and `falseFirst` |
| `listOps`, `maybeOps` and `eitherOps` | `Functional` for extra combinators and `Comonad`, `FunctionalInstances` for `Identity`, `FunctionalLaws` for concrete checks |

The original interface modules still work. An explicit re-export such
as `export (Monoid)` shares the original methods and laws. The new
interface names are already in scope. If an older module declares
its own `Functor` or `Monoid`, reuse the prelude declaration or choose
a different name for the local interface.

## Choose how to handle missing information

`head`, `tail`, `last`, `minimum`, `maximum` and `foldl1` require a
`NonEmpty` list. Use them when the caller can prove the list has a first
element. When emptiness is part of the problem, choose what it means.

```haskell
firstOrZero xs = fromMaybe 0 (headMaybe xs)
firstOfEach rows = mapMaybe headMaybe rows
allFirsts rows = traverseMaybe headMaybe rows

law emptyDefault = firstOrZero [] == 0
law nonemptyDefault x xs = firstOrZero (x:xs) == x
```

On `[[1,2], [], [3]]`, `firstOfEach` gives `[1,3]` and `allFirsts` gives
`Nothing`. Use `traverseEither` when the caller needs the first error.
Use `fmapMaybe` to transform the contents of one `Maybe` and `mapMaybe`
to select successful results from a list.

## Pick the operations you need

| Task | Useful bindings |
| --- | --- |
| Combine functions | `id`, `const`, `apply`, `compose`, `flip`, `on`, `curry`, `uncurry` |
| Work with products | `fst`, `snd`, `swap`, `first`, `second`, `both`, `zipPairWith`, `productMonoid` |
| Logic and order | `bool`, `not`, `iff`, `xor`, `implies`, `compare`, `comparing`, `min`, `max`, `clamp` |
| Optional values | `maybe`, `isJust`, `isNothing`, `fromMaybe`, `orElse`, `bindMaybe`, `catMaybes`, `sequenceMaybe` |
| Results with errors | `either`, `mapLeft`, `mapRight`, `mapBoth`, `bindRight`, `lefts`, `rights`, `sequenceEither` |
| Naturals | `succ`, `pred`, `even`, `odd`, `gcd`, `lcm`, `power`, `quotRem`, `divMod` |
| Build finite lists | `singleton`, `replicate`, `indices`, `range`, `append`, `concat`, `concatMap`, `reverse` |
| Transform and reduce | `map`, `foldl`, `foldr`, `foldMap`, `scanl`, `sum`, `product`, `all`, `any`, `and`, `or` |
| Inspect safely | `null`, `nonempty`, `length`, `uncons`, `headMaybe`, `tailMaybe`, `lastMaybe`, `initMaybe`, `atMay`, `maximumMaybe`, `minimumMaybe` |
| Split and combine | `take`, `drop`, `splitAt`, `takeWhile`, `dropWhile`, `span`, `break`, `zip`, `zipWith`, `unzip` |
| Search and order | `filter`, `partition`, `find`, `elemBy`, `equalBy`, `lookupBy`, `sortBy`, `sortOn` |
| Text | `isChar`, `isText`, `isDigit`, `isSpace`, `lines`, `words`, `unlines`, `unwords`, `intersperse`, `intercalate`, `showNat`, `parseNat` |

`power` uses binary exponentiation through `repeatCombine`. The same
algorithm can repeat an arbitrary monoid operation. For example,
`repeatCombine addition 3 4` gives 12.

Subtraction and `pred` saturate at zero. Division and remainder require a
`Positive` divisor. `quotRem n d` gives `Nothing` at zero and otherwise
returns `Just (quotient,remainder)`. `range lo hi` includes `lo` and
excludes `hi`. `atMay` takes a zero-based index first. `sortBy` uses
stable insertion sort. Its comparator returns `LT`, `EQ` or `GT`.

Text uses natural code points. `words` splits on ASCII whitespace,
`lines` splits on LF, and `parseNat` accepts a nonempty sequence of
ASCII decimal digits. All lists are finite. State and effects belong at
the `step` boundary.

## Collections

Import the modules you need. Each collection hides its constructors.
Updates produce a new value and leave the original available to callers.

| Module | Representation and operations |
| --- | --- |
| [Map](lib/Map.tel) | AVL tree with cached height and size. Search, insertion and deletion visit a logarithmic number of nodes. `mapEntries` returns pairs in key order. |
| [Set](lib/Set.tel) | Map with unit values. Includes union, intersection, difference, subset and disjointness. `keysSet` extracts the keys of a map and `restrictKeys` selects entries. |
| [Queue](lib/Queue.tel) | Two lists for FIFO work queues. `enqueue` pushes at the back and `dequeue` returns `Maybe (a, Queue a)`. Reversing the back list costs one pass when the front runs out. |
| [Array](lib/Array.tel) | Dense zero-based indices in a natural-keyed map. `pushArray` extends the array. Both `indexArray` and `updateArray` return `Nothing` out of bounds. |
| [Bytes](lib/Bytes.tel) | List of checked byte values. `packBytes` rejects values above 255. The builder appends bytes, chunks and fixed-width little-endian naturals, rejecting overflow. |
| [Graph](lib/Graph.tel) | Adjacency lists indexed by key. Supports transposition and strongly connected components in dependency order. |

Maps, sets and graphs take an explicit comparison. Use `compare` for
natural keys, `compareWith order` for a `TotalOrder`, or import
[Order](lib/Order.tel) for `compareList` and `comparePair`. Use
the same ordering for every operation on a collection and for both
operands of a union. The type checker cannot enforce this agreement.

```haskell
import Map
import Order

countNames names =
  let cmp = compareList compare
      counts = mapFromListWith cmp (+) (map (\name -> (name,1)) names)
  in mapEntries counts
```

`countNames ["x","i","x"]` gives `[("i",1),("x",2)]`.
`mapFromList` keeps the last value of a repeated key. `insertMapWith`
and `mapFromListWith` pass the new value to the combining function
first. `unionMap` prefers the left operand, and `unionMapWith` passes
the left value first.

```haskell
import Graph

groups = stronglyConnected compare
  [("parse",0,[1]),("scan",1,[2]),("advance",2,[1])]
```

Rows contain a payload, its key and its dependencies. Here `scan`
and `advance` form a single `Cyclic` group before `Acyclic "parse"`.
A self-edge also makes a singleton cyclic. The last row for each key
wins and references to absent keys are ignored. Order within a cycle
and between unrelated groups is unspecified.

The operation counts above describe the data structures. The cost of
comparing keys and evaluating arithmetic also matters. See the
[collection checks](test/prelude/Collections.tel) and
[graph checks](test/prelude/GraphChecks.tel) for executable examples.

## Derive a policy where you use it

Numeric equality works for `Nat`. Other domains can choose a comparison
explicitly. A reusable library can interpret a data declaration once and
leave the field comparison to its client.

```haskell
data Change a = Keep | Set a | Replace a a

equalChange = deriveEq (structure Change)
mapChange = deriveMap (structure Change)
everyChange = deriveAll (structure Change)

exact = equalChange (==)
byParity = equalChange (\x y -> x % 2 == y % 2)

law replacement x y z = iff (exact (Replace x y) (Replace x z)) (y == z)
law mapIdentity x y = exact (mapChange id (Replace x y)) (Replace x y)
law allFields x y = iff (everyChange even (Replace x y)) (even x && even y)
```

`byParity (Set 1) (Set 3)` is true and `exact (Set 1) (Set 3)` is false.
Try [Change.tel](examples/surface/Change.tel) to see both
operations coexist without instance selection. The three derivations
are ordinary definitions at the end of the prelude. A module may export
only the chosen operations. See [the language guide](surface-language.md)
for private representations and recursive layers.

## What is proved

A Boolean `law` is a proposition checked for arbitrary inputs. A false
or unproved law fails compilation even in an unused library. It disappears
before execution. An `ensures` clause publishes a result property that
callers may rely on, such as the length of an append. Use `assert p x`
to discharge a local proof and keep `x` as the result.

An interface can also carry [equational laws](surface-obligations.md).
Every `Functor` must preserve identity and composition, including the
`fmap` inherited by `Traversable`. The prelude uses the two arguments
of `mapNested` to prove the same laws for nested mapping. It proves
the bounds of `clampWith` for any total order. The upper bound needs
the premise `le order low high === True`.

The verifier uses symbolic values, case splits, arithmetic and limited
induction. It treats callback answers independently. For example, the
[properties module](test/prelude/Properties.tel) proves preservation
of length by `map`. It also runs list identity, composition, associativity,
fold, split, traversal and sorting checks on finite inputs. The
[generic checks](test/prelude/Generic.tel) compare the two columns
above and exercise a foldable container with no map. The
[examples module](test/prelude/Examples.tel) exercises error order,
decimal round trips, text and stable sorting.

`cabal test cli-test` runs the closed examples as named Boolean tests
and sends generated inputs to the remaining `step` functions. To run
just the closed examples, use `cabal test cli-test --test-options=--prelude-examples`.
For one module, run `telomare test test/prelude/Examples.tel`.
Finite checks provide evidence only for the tested inputs.

## At the host boundary

Import [Boundary](lib/Boundary.tel) to write a transition of type
`s -> i -> (s,o)`. Use `step = numbers transition` for numeric state,
input and output. The adapter checks each incoming number and defaults
malformed values to zero. For other protocols, use

```haskell
step = machine restore save decode encode transition
```

`restore` handles zero at startup and every possible resumed state.
`save` writes a state that `restore` should recover. The types of these
functions must agree with the transition. Test the round trip and the
wire format separately. [Stats](examples/surface/Stats.tel) checks the
entire saved pair and ignores malformed input.

A host tree has type `Fix List`. `emptyTree` is `PackFix []`, and
`treeCons x (PackFix xs)` builds `PackFix (x:xs)`. `forest` exposes
the list. The first child and remaining tree are `firstTree` and
`restTree`, both defaulting to the empty tree. `isPair` tests for a
nonempty list. `same` compares trees structurally.

* `isNumeral` tests whether every child is empty. `withNat fallback f t`
  calls `f` with the checked numeral or returns the fallback. `decodeNat`
  returns a `Maybe Nat` and `readNat fallback` returns a `Nat`.
  Encode numbers and Booleans with `natTree` and `boolTree`.
* `spine` counts children, including nonempty ones. `fewerChildren`
  compares counts. `extendTree x y` prepends one empty child to `x`
  per child of `y`. `trimTree x y` drops that many, stopping at zero.
  The [low-level counter](examples/counter.tel) illustrates this
  distinction. On input `(1,0)` it adds one. The checked counter adds zero.
* The underlying list operations are `shorter xs ys`, `shorterThan xs n`,
  `dropLength xs ys`, `lengthProduct xs ys` and `tailOrEmpty xs`.
  `dropLength` drops as many elements from `xs` as there are in `ys`.
  `lengthProduct` multiplies the lengths. For lists of trees, `firstOrLeaf`
  returns the first child or an empty tree. `prependLeaves t xs` prepends
  one empty child to `t` per item in `xs`.
