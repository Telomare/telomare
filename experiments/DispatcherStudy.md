# Reducing Haskell allocation in the arena dispatcher

**The arena now uses the [combined dispatcher](Dispatcher-unit.patch).**
Prepared reverse 64 used 258 Haskell heap
bytes per call, down from 85,563, while creating exactly the same 196
arena pairs. Prepared Fibonacci 14 used 85% fewer Haskell bytes and ran
33% faster. The interpreter remains the default. Cost models are unchanged.

## Where the allocations came from

The [profile](ExecutionProfile.md) found that even an immediate-fuel loop
with no arena allocations created about 160 Haskell heap bytes per trip.
GHC's final STG showed boxed program counters, a saved-root list and an
allocation context on the back edge. The first experiment addresses the
dispatcher. The second also addresses bookkeeping on every allocation.

* The [first patch](Dispatcher-word.patch), labeled `word`, forces the
  program counter even in the instruction-limit clause so GHC can pass
  it unboxed. A positive immediate fuel decrements directly. Enter and
  Back never store zero as active fuel. For larger or structured fuel,
  the existing tail operation still protects the old fuel and next state.
  Inlining projections, construction and the allocation check lets GHC
  skip building collection arguments on common paths. The actual writes
  to install a cell remain in a separate helper.
* The [combined patch](Dispatcher-unit.patch), labeled `unit`, also
  replaces repeated updates of boxed integers and the immutable Stats
  record with ten unboxed integer slots in one mutable array. The first
  three hold free-list head, occupancy and sweep extent. They survive
  step resets. The other seven supply snapshots of the existing public
  statistics. Installation returns unit so the caller constructs the
  tagged address directly. Both patches apply independently to the
  original Machine.hs.

For 2,048 iterations, the back-edge control fell from 328,312 Haskell
bytes to 144 with the first patch. The matched pair-building loop still
used 246,020 bytes. The combined patch reduced that to 352 bytes while
keeping all 2,048 arena allocations. The back-edge control rose slightly
to 232 bytes. These figures include fixed harness and snapshot overhead.

## Prepared execution

[Median CPU microseconds per call](DispatcherStudy.csv) using the
[existing harness](ExecutionProfile.hs). The last column shows Haskell
heap allocation during prepared arena execution. Digits is the interpreter
with intrinsics enabled, measured in the candidate build.

| Workload | Arena baseline | First patch | Combined | Digits | Heap bytes before → combined |
|---|---:|---:|---:|---:|---:|
| Reverse 64 | 9.54 | 6.84 | 5.55 | 4.34 | 85,563 → 258 |
| Fibonacci 7 | 21.30 | 16.81 | 14.57 | 15.93 | 192,407 → 30,172 |
| Fibonacci 14 | 613.51 | 486.66 | 408.21 | 454.71 | 5,448,096 → 829,496 |
| Sum 16 | 7.09 | 5.40 | 4.40 | 4.69 | 65,375 → 5,854 |
| GCD | 1.54 | 1.19 | 1.00 | 0.83 | 16,241 → 3,065 |
| Wide GCD | 4.17 | 3.97 | 3.86 | 0.31 | 34,192 → 30,696 |
| Pair loop | 69.67 | 52.47 | 39.02 | 51.75 | 803,564 → 352 |

In-memory Fibonacci 7 at 128 cells improved from 23.81 to 17.22 µs
with four collections in both runs. With default capacity the same
session took 22.67 and 16.83 µs respectively, with one collection.
Counter rose from 450 to 466 ns per session call despite faster
prepared execution. Building snapshots has a cost even on short steps.

## Complete CLI

[Median elapsed milliseconds](DispatcherCLI.csv) over nine launches per
configuration, rotating order. Each run includes compilation, input,
execution, output and flushing. Prediction is disabled.

| Workload | Records | Arena baseline | Combined | Digits |
|---|---:|---:|---:|---:|
| Counter | 30,000 | 38.46 | 38.99 | 34.57 |
| GCD | 1,500 | 8.06 | 7.22 | 6.55 |
| Sum 16 | 3,000 | 35.69 | 28.83 | 36.88 |
| Reverse 64 | 2,000 | 77.81 | 68.29 | 64.65 |
| Fibonacci 7 | 1,000 | 27.46 | 22.17 | 21.25 |
| Fibonacci 14 | 300 | 199.44 | 146.50 | 140.54 |
| Wide GCD | 5,000 | 57.75 | 56.06 | 25.01 |

The CLI grew from 3,956,880 to 4,002,824 bytes (1.16%). These are local
GHC 9.12.4.20261102 results with -O1. Small timing changes may be noise,
and inlining decisions can change with compiler versions. Allocation
counts describe cumulative Haskell traffic, separate from peak memory
and arena accounting. The largest remaining gap here is wide division.
For list workloads, exact counting and output formatting remain important.

## Validation and reproduction

The [runner](run-dispatcher-study.sh) reverses the later instruction and
counter changes in a temporary tree to obtain `unit`. It then reverses
the combined dispatcher patch to recover
`base`, then applies the first patch to a fresh baseline for `word`.
The arena suite also checks that resetting step counters retains pinned
cells and seeds peak occupancy from live storage.
All 189 timed CLI batches matched digits stdout. The profile checks each
complete result and tests the exact instruction budget and one below it.
All variants matched on instruction counts, arena pair and limb counts,
session collections and swept slots.

Both baseline and combined builds passed the arena suite, including
36,960 forced-collection comparisons, 43,896 primitive comparisons,
472 fixture advances and rollback checks for all four reclamation
policies. A temporary test hook captured full results before the policy
comparison discarded policy-specific fields. All 25,136 records matched
byte for byte across builds, including output, refusals and every reported
counter on success.

~~~sh
bash experiments/run-dispatcher-study.sh check
bash experiments/run-dispatcher-study.sh profile > /tmp/dispatcher.csv
bash experiments/run-dispatcher-study.sh cli > /tmp/dispatcher-cli.csv
~~~
