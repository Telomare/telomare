# Wide loop fuel with unchanged arena accounting

Bounded flat dispatch now uses the [bounded implementation](FuelBatch-bounded.patch). It kept the arena's refusals and statistics in the tested
cases, and beat the baseline in 93 of 96 paired wide GCD rounds. The
[exact variant](FuelBatch-exact.patch) is attractive if a future debugger
needs to expose the numerical value of private fuel.

## Why the earlier cap fails

The [profiling control](GCDScaling.md) substitutes an immediate counter
at loop entry. In the [new tests](FuelBatchControl.csv) with instruction
limits, that turned 576 heap refusals and 40 scratch refusals into successes.
Another 642 refusals changed to instruction limits. The control also
changed statistics for many otherwise identical outcomes. Restricting
that cap to bounded execution would still change the resource contract.

## Two ways to keep the original allocation pattern

Both candidates intervene only on a continuing Back. This handles wide
suffixes reached through ordinary pairs and leaves exits untouched.
Both require at least two 64-bit limbs and a leading limb of at least
two. They check scratch before allocating. With OnFull collection, an
unindexed heap and enough free cells for the entire chain, they pop the
same free-list slots in the same order as the original allocator. They
link each new limb to the previous one and update the counters once.
The highest popped address determines the sweep bound even if the list
has holes. Occupancy increases monotonically, so the final occupancy is
also the peak for the batch.

When the free list is short, the standard path still runs. This matters
because a collection could recover enough space, or an allocation could
fail partway through. Indexed arenas and forced collection always use
the original path. Both prototypes leave the source untouched, including
when a frame slot, enclosing loop or pinned state still holds it.

* Exact gathers the payload into scratch and subtracts one with borrow.
  The leading digit condition guarantees the result fits the same number
  of cells. It works with or without an instruction limit.
* Bounded checks the chain length against scratch capacity and creates
  a private chain of the same length with every payload word set to
  its maximum. It requires a nonnegative instruction limit. An unbounded
  call or negative internal sentinel uses the original path.

For n ≥ 2 limbs, let S = 2^(64(n−1)). The original fuel is at least
2S and less than 2^64 S. On the supported 64-bit host at most 2^63−1
instructions remain, and each decrement requires at least one instruction.
Consequently the original fuel stays above S for the rest of the call.
The substitute also stays above S, even if later decrements fall back
to the exact path. Both counters remain nonzero and require n cells and
n scratch words on every decrement. The loop body only receives the state.
Collection follows the second field of a limb and ignores its numerical
payload. The substitute never leaves the private fuel slot. This argument
would need revisiting if dispatch could resume with a replenished budget,
if fuel became observable, or if the instruction counter grew wider.

## Measurements

Median CLI microseconds per record in the [repeat](FuelBatchRepeatSummary.csv).
The two savings columns compare bounded against base in each trial.

| Input bits | Base | Exact | Bounded | First saving | Repeat saving |
|---|---:|---:|---:|---:|---:|
| 60 | 6.14 | 6.11 | 6.13 | — | 0.2% |
| 128 | 21.38 | 21.10 | 20.51 | 4.9% | 4.1% |
| 256 | 56.91 | 54.68 | 52.03 | 7.9% | 8.6% |
| 512 | 161.05 | 148.82 | 143.29 | 10.4% | 11.0% |
| 1,024 | 500.99 | 440.29 | 435.23 | 14.6% | 13.1% |

Exact alone saved about 12% on 1,024-bit inputs in both trials. Most
of the largest-width gain comes from batching. The bounded representation
also helps at 128 and 256 bits where exact gained less. The small control
never used either fast path. Small differences are inconclusive.

The [first trial](FuelBatch.csv) used seeds 3 and 4 from the
[stream generator](WideStreams.py). The [repeat](FuelBatchRepeat.csv)
used seeds 5 and 6 and added 60-bit inputs. Each batch repeats one input
stream twice. The [driver](FuelBatch.py) rotates engine order across
six rounds per seed, reversing direction for the second seed. Timings
include startup and I/O. All 324 batches matched Python's math.gcd.
The final part of the first trial overlapped a test build. The repeat
ran separately. See the [first summary](FuelBatchSummary.csv) for
the paired comparisons.

## Verification and next step

Each prototype passed the arena suite and matched the integrated build
on 90,554 trace rows. These include 16,618 [fuel cases](FuelBatchChecks.hs),
4,032 [stateful steps](FuelSessions.hs), 25,136 existing session traces,
12,128 budget cases and 32,640 limb cases. Tests cover width boundaries,
ordinary prefixes, aliased input, nested loops, scratch overflow from
a product, tight heaps, instruction limits, rollback and all four session
policies. The runner reconstructs the earlier baseline in a temporary
directory by reversing the integrated patch.

The implementation records the width argument next to bulkTail.
[ControlChecks](../test/arena/ControlChecks.hs) compares bounded and
unbounded execution including statistics. [SessionChecks](../test/arena/SessionChecks.hs)
observes the original value through an alias retained across steps.
The [arithmetic result study](ResultBatch.md) investigates reusing the
allocation loop for exact payloads.

Run from the repository root with GHC, patch and Python 3.10 or newer.
The measurements used GHC 9.12.4.20261102 at -O1. Set PYTHON if needed.
Omit FUEL_CPU to use default affinity. The directory argument saves CSVs.

~~~sh
FUEL_CPU=3 bash experiments/run-fuel-batch.sh /tmp/fuel-batch-results
~~~
