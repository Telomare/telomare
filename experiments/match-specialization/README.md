# Specializing a match inside its producer

[Child origins](../child-origins/README.md) · [Scoped traversal](../scoped-traversal/README.md)

**The compiler can specialize an immediate match to expose children or eliminate a temporary view.**
A match on a freshly returned layer can run in each arm that built it.
This lets the existing pattern compiler see each child directly.
The [prototype](split.patch)
needs no new language construct or termination rule. Making this
transformation routine can substantially increase code size.

## What it buys

Consider [Ambiguous](../child-origins/Ambiguous.surface). A reader
chooses a child based on a runtime test and wraps the result in `More`.
The caller recurses after matching `More x`. Both possible children are
strict subtrees, but one call site has two different paths. The
[experimental origin analysis](../child-origins/Origins.hs) conservatively
rejects it. The [current analysis](../../docs/compiler.md#choosing-among-children)
keeps both paths even when the view is bound to a name.

The effect of specialization on the pair arm is equivalent to this code.

```haskell
size (PackFix (l:r)) =
  if isPair l then 1 + size l else 1 + size (PackFix r)
```

Each recursive call now has one exact origin. The branches are mutually
exclusive, so the fuel analysis can still choose linear fuel. In
[Duplicate](../child-origins/Duplicate.surface) both visits happen in the
same arm. The prototype retains the exponential fuel warning and returns
16 on input 4. Tests also exercise left and right children independently.

For real syntax, [Delayed](../child-origins/Delayed.surface) returns a
typed view to its caller. [Consumer](../child-origins/Consumer.surface)
manually passes the visitor into the reader. Both leave the lists of
definitions and case alternatives on the wire until visited.

| Visitor | Stock | Automatic specialization |
| --- | --- | --- |
| Consumer | 76,851 Core nodes | Identical to stock |
| Delayed | Rejected | 76,851 Core nodes |
| [Fused](../scoped-traversal/Fused.surface) | Rejected | Rejected |

The stock column uses the elaborator from `a27a7b3`. The current compiler
accepts Delayed and Consumer. Their reachable erased IR listings agree after
renumbering local names and instances in call order. The two Core terms
differ. The [listing comparison](normalize.pl) omits origin metadata and
does not establish Core identity. The eager prototype, the broader retry
and the current targeted retry produced identical Core for Delayed.

All three builds of Delayed matched both Haskell free-name
functions on 476 parsed definitions and the linked mode on 419 definitions.
The driver checks IR against Core, exact name sets, uniqueness and state.
Digits time and peak space matched Consumer on the three measured inputs.

| Input | Time | Peak space |
| --- | ---: | ---: |
| Recursion.cata | 12,864 | 318 |
| Cases.group | 42,066 | 354 |
| Scope.visit | 213,091 | 1,477 |

Fused still builds fresh lists with `map` and `collect`. No local match
can turn those results into projections of the original argument.

## How the experiment works

[Elab](../../src/Surface/Elab.hs) emits an `RIf` for a runtime choice.
The prototype keeps the compile-time result of each arm alongside the
ordinary result name when the leaves are known pairs or numerals.
At a refutable match on that name it opens the conditional only if it
is the most recent statement in the current block. It reuses each arm's
statements once, in order, then resumes matching on its known result.
The condition is evaluated once. Ordinary dead-code elimination removes
unused construction after verification.

Three restrictions keep this experiment small.

* Binding a result, storing it in a field or partially applying a function
  discards eligibility. [Shared](Shared.surface) binds a value and uses
  it twice. [Between](Between.surface) evaluates another argument and
  checks an annotation between production and consumption. Both retained
  their stock IR listings and Core. Even the single use in
  [Named](Named.surface) is too indirect for this transformation.
  The current [descent analysis](../../docs/compiler.md#following-fields-through-a-view)
  can follow the field across the binding without opening the match.
* One opening has at most 16 leaves. The matcher can follow the nested
  choices of this producer. While resuming the consumer, it suppresses
  further openings in that instance. The experimental limit controls the
  width of one producer. Total generated code can still grow.
* The retry policy first elaborates normally. If structural classification
  fails, it tries a fresh elaboration with this transformation enabled
  inside recursive instances. It selects the retry only if the classifier
  succeeds. This uses `checkTermination` to choose IR. The ordinary proof
  pipeline must still validate the selected program, including measures
  and calls used only in proofs.

[Checked](Checked.surface) exercises obligations dependent on a branch.
[BadProducer](BadProducer.surface), [BadConsumer](BadConsumer.surface)
and [BadRetry](BadRetry.surface) retained the stock annotation errors,
including the discarded payload. A rebuilt parent, an arm returning the
whole input, and an unchecked projection at zero remain rejected.
[Agree](../child-origins/Agree.surface) has no consumer match to open.
The previous origin analysis handles that case.

## Why retry

[Probe.hs](Probe.hs) generates a producer with N possible payloads under
the same tag. Each payload selects the same 20-addition consumer. An
eager build opens eligible matches everywhere. The retry build leaves
these already accepted programs unchanged.

| Producer leaves | Stock and retry Core nodes | Eager Core nodes |
| ---: | ---: | ---: |
| 2 | 1,803 | 3,040 |
| 4 | 2,261 | 6,250 |
| 8 | 3,225 | 12,718 |
| 16 | 5,345 | 25,846 |
| 17 | 5,628 | 5,628 |

At 16 leaves, on input 1 the eager version reduced Digits time from
1,343 to 1,224 and peak space from 34 to 28. Its Core grew by a factor
of 4.8. At 17 leaves the guard intervened. In a combined program a
separate recursive function needs a retry. Retrying the entire program
without restricting the rewrite to recursive bodies reproduced eager
growth at 26,402 nodes. Restricting it to recursive bodies yielded 5,905.

The eager build also changed the generated TicTacToe C binding, failing
the checked-in binding comparison. The other six Cabal suites passed.
The retry build passed all seven suites in a separate project copy.

## Targeting individual groups

The [current elaborator](../../src/Surface/Elab.hs) records immediate
matches on its first pass. The [termination classifier](../../src/Surface/Termination.hs)
identifies groups that need more than direct matches, including
proof-only calls. Within those groups, the compiler retries unbounded
instances and instances where splitting an immediate match could
eliminate the temporary view. It selects them by specialization key
and reclassifies the entire candidate. For unbounded groups it can also try
[bounded callback unfolding](../recursive-callbacks/README.md) before
falling back to the original IR. All proof checks still apply.
The specialization cache version changed to prevent reuse of older IR.

In [the callback regression](../../test/cases/ok_match_retry.surface)
`walk direct` has a direct bound. `walk choose` can eliminate its view
on a retry. Matching by source definition would select both.
The test compares the erased body
of `walk direct` with its body when compiled alone. The
[mutual regression](../../test/cases/ok_match_mutual.surface) exercises
field recovery and immediate matches across two parameter orders.

One retry can still expand multiple matches in a selected body. The
16-leaf limit controls one site. It does not guarantee smaller code.
For shared values, every possible path at a recursive call must descend
from the same parameter.

### Separate timing observation

An earlier [callback fixture](Twice.surface) passes the reader as an
argument and adds a score computed from the selected child. Compiling
this file alone exceeded a six-second cutoff both at `a27a7b3` and with
the targeted retry. The cause is unconfirmed. The regular driver excludes
this slow case. To reproduce it separately after building the compiler,
run `timeout 6 "$(cabal list-bin exe:newlang)" check experiments/match-specialization/Twice.surface`.

## Reproduce

Run the following from the repository root with GHC, project dependencies,
GNU patch and Perl. The script uses Git to read Elab at `a27a7b3` for
the three historical comparisons, then checks the current implementation.
The historical builds translate checked numerals and coverage fallbacks
to their original syntax and call the current termination checker.

```sh
sh experiments/match-specialization/run.sh
```

Run `cabal test all` for the production policy. To reproduce the earlier
retry prototype in an isolated copy, use the following commands. Set
`eager = True` in the patched copy before building for the eager comparison.

```sh
work=$(mktemp -d)
git archive a27a7b3 src app test examples lib runtime newlang.cabal experiments | tar -xf - -C "$work"
patch -d "$work" -p1 --fuzz=0 < experiments/match-specialization/split.patch
(cd "$work" && cabal build all --enable-tests --offline && cabal test all --offline)
```
