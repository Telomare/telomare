# Migrating from Raw to typed entry points

The seed and the bootstrap now use `Fix List` for host trees.
[Boundary](../../lib/Boundary.surface) keeps the protocol in one place.
The [checked counter](../../examples/surface/CheckedCounter.surface)
declares its transition as `Nat -> Nat -> (Nat,Nat)`. The [statistics
example](../../examples/surface/Stats.surface) stores two numbers and
skips malformed inputs. The bootstrap still accepts a single module
without imports. Its [counter](../../examples/counter.surface) uses the
lower-level tree functions directly.

## Choosing the policy

Every state and input tree is admissible with its exact sizes
([spec, §8](../../spec.txt)). On each call, `machine` restores the
state, decodes the input, runs the transition, then saves the state and
encodes the output. The type checker requires the transition to return
the same state type it accepts. The author of the adapter still needs to
check that saving and restoring agree and that the encoding matches the
host's protocol. The [game](../../examples/tictactoe.surface) retains
its tag and field list format.

`numbers` defaults invalid state and input to zero. The old counter
performed arithmetic on right spines. On inputs `2, 3, (1,0), 5` it
returns `2, 5, 6, 11` because the malformed numeral has spine length one.
The checked version returns `2, 5, 5, 10`. Resuming from `(1,0)` with
input zero preserves that tree under the old addition and returns zero
under the checked policy. Choose explicitly when migrating a protocol.

## Source changes

Every finite binary tree is a list of the left subtrees along its right
spine. Recursing into each left subtree gives the existing type `Fix List`.
`PackFix` erases to identity and a list cell already uses the host pair.
Opening or closing this representation requires no conversion pass.

| Previous source | Equivalent source |
| --- | --- |
| `Raw` | `Fix List` |
| `RawZero` | `emptyTree` in expressions, `PackFix []` in patterns |
| `RawPair x y` | `treeCons x y` in expressions, match `PackFix (x:ys)` and use `PackFix ys` for the old right subtree |
| `rawList`, `listRaw` | `forest`, `PackFix` |
| `rawFst`, `rawSnd` | `firstTree`, `restTree` |
| `rawNat`, `rawBool` | `natTree`, `boolTree` |
| `Nat x` as a predicate | `isNumeral x` |
| `if Nat x then f x else z` where `f` expects a number | `withNat z f x` |
| `rawAdd`, `rawSub`, `rawLt` | `extendTree`, `trimTree`, `fewerChildren` |
| `rawMul x y` | `natTree (lengthProduct (forest x) (forest y))` |
| `wire Input = Raw` | `wire Input = Fix List` |

A Boolean test never changes the type of a variable. `withNat` validates
once and passes a numeral to the callback. The [prelude](../../prelude.md#at-the-host-boundary)
also supplies `decodeNat` and `readNat`.

## Reproduce the comparison

Run `experiments/typed-boundary/check.sh` from the repository root with
Git history, GHC and the local Cabal dependencies. The script builds
the seed from commit `25ea61c` in a temporary directory. It compares the
emitted Core against the current checkout for every example in that
revision. It also compares both output and saved state for every pair of
trees with up to four nodes each, plus longer traces, and checks malformed
resumes for the statistics example. The comparison omits predictor
generation. The CLI suite independently checks the wrapping counter's
state invariant and resource limits.

All 45 example steps emitted byte-identical Core at migration. All
23,805 small boundary comparisons passed. The first prototype used
ordinary recursive definitions for some tree operations. Only 30 steps
then emitted identical Core. Reusing Core projections, length comparison
and spine arithmetic through typed operations restored all 45. The
[wrapping counter](../../examples/surface/WrappingCounter.surface) retained
its original predictor and certified bounds.

Exact `Core.Cost.measure Digits` results for state 2 and input 3 include
inherited storage. Each control shares the sum with a let binding.

| Implementation | Time | Space |
| --- | ---: | ---: |
| Original spine arithmetic | 15 | 15 |
| [Explicit validation](Checked.surface) on the original seed | 266 | 22 |
| Typed numeric adapter on the current seed | 266 | 22 |

The two checked programs produced identical Core. The difference from
the first row measures the cost of validating arbitrary trees.
