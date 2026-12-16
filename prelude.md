# The prelude

Every `.surface` module starts with the exports of
[Prelude.surface](lib/Prelude.surface). The compiler embeds the library
and checks it once per process. Run `newlang types lib/Prelude.surface`
to see its inferred types and contracts, or `newlang check lib/Prelude.surface`
to verify a local edit. Rebuild the compiler to embed that edit.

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
| Work with products | `fst`, `snd`, `swap`, `first`, `second`, `both` |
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

Subtraction and `pred` saturate at zero. Division and remainder require a
`Positive` divisor. `quotRem n d` gives `Nothing` at zero and otherwise
returns `Just (quotient,remainder)`. `range lo hi` includes `lo` and
excludes `hi`. `atMay` takes a zero-based index first. `sortBy` uses
stable insertion sort. Its comparator returns `LT`, `EQ` or `GT`.

Text uses natural code points. `words` splits on ASCII whitespace,
`lines` splits on LF, and `parseNat` accepts a nonempty sequence of
ASCII decimal digits. All lists are finite. State and effects belong at
the `step` boundary.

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
Try [Change.surface](examples/surface/Change.surface) to see both
operations coexist without instance selection. The three derivations
are ordinary definitions at the end of the prelude. A module may export
only the chosen operations. See [the language guide](surface-language.md)
for private representations and recursive layers.

## What is proved

A `law` is a Boolean proposition checked for arbitrary inputs. A false
or unproved law fails compilation even in an unused library. It disappears
before execution. An `ensures` clause publishes a result property that
callers may rely on, such as the length of an append. Use `assert p x`
to discharge a local proof and keep `x` as the result.

The verifier uses symbolic values, case splits, arithmetic and limited
induction. It treats callback answers independently. For example, the
[properties module](test/prelude/Properties.surface) proves preservation
of length by `map`. It also runs list identity, composition, associativity,
fold, split, traversal and sorting checks on finite inputs. The
[examples module](test/prelude/Examples.surface) exercises error order,
decimal round trips, text and stable sorting. `cabal test cli-test` runs
these examples on both backends. Finite checks provide evidence only
for the tested inputs.

## At the host boundary

Use `decodeNat` for a checked conversion, `readNat fallback` for a default,
and `rawNat` or `rawBool` to encode a result. `rawList` and `listRaw` view
a tree as a finite list of raw left children and vice versa. `same`
compares two raw trees structurally. `spine` counts right edges even on
malformed numerals. `rawFst`, `rawSnd`, `rawAdd`, `rawSub`, `rawMul` and
`rawLt` expose the core tree operations for protocols that use them.
For example, `rawAdd x y` prepends as many zeros to `x` as there are
right edges in `y`. Use ordinary numeric operations after validating
inputs when you need numeric results.
