# Recovering guard facts for a callback

At `a8d71c9` the [seed loses a fact about a captured list](../../docs/self-hosting.md#capturing-a-list-after-equalby).
The failing step compares `xs` with `[]`. The false branch maps a
function that takes `head xs` over an independent list.

The direct call works because testing the precondition of `head`
considers the case where `xs` is empty. At that point both inputs
to `equalBy` are known. Evaluating it contradicts the guard and rules
out that case. The callback proof starts in a fresh world. Neither the
guard nor a lower bound on `xs` has reached that world.

## Rule at `8c012a2`

The measurements below describe the original retry. The current
[loop proof](../ProveCore.md#the-integrated-pass) keeps the caller's
guard for fixed parameters. The test driver still calls the current
compiler `retry`.

Try the ordinary callback proof first. On failure, [the prover](../../src/Surface/Prove.hs)
revisits folded calls with a known result shape and an argument shared
with the callback. It allows the selected function to unfold when any
one of the arguments it inspects is known. Recursive unfolding still
requires progress or fully concrete inputs. The rule for waking other
suspended calls stays unchanged.

Replay each guard separately and unify its result with the original
result. In the example this eliminates the empty case. Keep only the
argument length bounds common to every surviving branch of that guard.
If no branch survives, take no new facts from it. Combine the bounds
from all the guards and retry the callback proof once. The callback
still has to preserve its hypotheses on recursive edges. There is no
rule for a particular prelude name and no new kind of induction hypothesis.

This is conservative. Two branches proving minimum lengths two and
three both establish a first cell. Intersecting their recorded facts
can miss the common second cell. A single expensive guard can also
consume the remaining proof budget. The [proof argument](../../proofs/obligations.md#rule-6)
explains which facts may cross into the callback.

## Alternatives

* Allowing a literal zero alongside argument positions in `FCall` proved
  16 of the 64 safe callbacks below. It covers comparisons against `[]`.
  A singleton containing a varying value still has no argument position.
* Trying to refute an empty capture proved 32 of 64. It establishes a
  first cell but gives no exact length or second cell.
* Allowing any known input to trigger unfolding proved all 64, but
  repeatedly reopened `map` on a fixed capture as the traversal advanced.
  A small test that the seed checks in under a millisecond exceeded
  five seconds. Restricting the change to ordinary calls avoids this
  problem. This is the **initial** column below.
* Even restricting early unfolding to a parameter that decreases on
  every self-call had the same slowdown on independent comparisons.
  Each call is bounded, but splitting on each unrelated list multiplies
  the branches for later calls.
* Replaying ten guards together after failure took about 134 ms.
  Each comparison shared a threshold with the callback but tested a
  different list. Trying a separate callback proof per guard took
  about 6 ms but missed a callback needing both `head xs` and `head ys`
  after separate tests. Combining independently established bounds
  handled both requirements. The ten-guard tests took about 8 ms each
  with and without a final guard that established the required bound.

## Reproduce

Run `experiments/guard-replay/run.sh` from a checkout with commit
`a8d71c9` available. The script builds the previous seed and the initial
unfolding variant in a temporary directory. It compares both with the
current prover (retry) on the same IR. [Study.hs](Study.hs) combines two predicates, both argument
orders, literal lengths zero through three, both Boolean outcomes,
four access requirements and three call sites. The second predicate is
a local recursive definition that compares lengths.

| Accepted programs | Cases | Seed | Initial | Retry |
| --- | ---: | ---: | ---: | ---: |
| Safe direct use | 32 | 32 | 32 | 32 |
| Safe capture in `map` | 32 | 0 | 32 | 32 |
| Safe capture in `foldl` | 32 | 0 | 32 | 32 |
| Unsafe use | 288 | 0 | 0 | 0 |

The interpreter executes each program on 196 input pairs with
obligations enabled. Every unsafe case has a concrete failure.
Two extra tests cover a fixed capture. A third checks that a singleton
at the start of a fold cannot justify taking the tail again on the
second iteration. All three provers reject that program. A fourth
checks the callback that needs two guards.

The seed and retry also agree on diagnostics and linearity evidence
for the 323 bootstrap examples that reached the prover. Another 30
sources stopped before that comparison. These checks provide finite
evidence only.

Local CPU times for individual proofs, excluding elaboration, illustrate
the cost of eagerly splitting unrelated cases. The comparisons supply
output data and have no bearing on the final guarded access.

| Input | Seed | Initial | Retry |
| --- | ---: | ---: | ---: |
| Two independent comparisons | 0.42 ms | 0.99 ms | 0.39 ms |
| Six independent comparisons | 0.77 ms | 378 ms | 0.73 ms |
| One comparison with 48 cells | 0.46 ms | 134 ms | 0.41 ms |
