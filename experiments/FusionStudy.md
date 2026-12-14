# Instruction fusion in the arena

**Keep the current dispatcher.** Fusion eliminated about one in five
dispatches on these workloads. Five prototypes preserved the tested
semantics, but none gave a consistent improvement across the workload
mix. Fibonacci 14 benefited most. The [allocation follow-up](FusionAllocation.md)
identifies and removes the extra Haskell allocation observed here.

## Where fusion applies

The [trace runner](run-fusion-trace.sh) instruments a temporary copy
of the machine and runs one record per program. It records the executed
opcode pairs and whether the second program counter immediately follows
the first. Each record must match the digits interpreter. The traces
are separate from the timing builds.

| Workload | Original dispatches | Combined dispatches | Reduction |
|---|---:|---:|---:|
| Fibonacci 14 | 49,479 | 38,493 | 22.2% |
| Reverse 64 | 849 | 654 | 23.0% |
| Sum 16 | 633 | 479 | 24.3% |
| Small GCD | 125 | 98 | 21.6% |
| Wide GCD | 34 | 28 | 17.6% |
| Mixed GCD | 619 | 478 | 22.8% |
| Fibonacci GCD | 2,478 | 1,908 | 23.0% |

The [original trace](FusionTrace.csv) contains 6,111 adjacent pair
constructions in Fibonacci 14. Opportunities overlap. The [combined
trace](FusionCombinedTrace.csv) executes 3,673 double constructions,
2,438 projection pairs and 4,875 projection-and-test operations. These
10,986 avoided dispatches leave the logical instruction count unchanged.
The final column in both trace files counts visits to the dispatcher.

## Semantics

All variants replace the first jump during tape preparation and keep
the second instruction intact. Incoming edges can still enter at its
original address. Tape length, root maps and fuel slots stay unchanged.
The first instruction commits its result before a one-instruction budget
expires. Each potentially allocating operation uses its original
collection site. The fused paths charge two instructions when both run.

* [Pairs](Fusion-pairs.patch) fuses consecutive constructors. The first
  result goes into the frame before reloading the next operands, so
  aliasing, root visibility and allocation order stay intact.
* [Project](Fusion-project.patch) reads both sides of one source when
  the first destination leaves that source intact. It also fuses either
  projection with a test of its result. Right projection can decrement
  wide values and retains the original scratch and collection checks.
* [Combined](Fusion-combined.patch) enables both sets of patterns.
* [Strict](Fusion-strict.patch) additionally inlines the continuation
  that charges two instructions and forces its target even at the limit.
* [Branch](Fusion-branch.patch) restricts fusion to a projection and its
  test and uses local continuations in the dispatcher.

## Measurements

[Prepared CPU time](FusionStudy.csv) in microseconds per call. The
baseline includes the integrated [instruction and counter changes](CellStudy.md).
The control loops exercise ordinary dispatch without repeated fusion.

| Workload | Baseline | Pairs | Project | Combined |
|---|---:|---:|---:|---:|
| Fibonacci 14 | 389.25 | 358.71 | 364.16 | 363.00 |
| Reverse 64 | 5.07 | 5.22 | 5.14 | 5.22 |
| Sum 16 | 3.99 | 4.00 | 3.91 | 4.01 |
| Fibonacci GCD | 40.03 | 42.00 | 38.85 | 42.06 |
| Immediate back edges | 15.39 | 15.44 | 15.83 | 15.74 |
| Pair loop | 34.87 | 34.34 | 35.16 | 35.46 |

In the [first CLI comparison](FusionCLI.csv) Fibonacci 14 fell from
124.34 ms to 123.01 ms with combined, while reverse rose from 65.97 to
74.04 ms. That reverse slowdown did not repeat in the [second CLI
comparison](FusionStrictCLI.csv), which measured 66.31 versus 65.60 ms.
The [strict control](FusionStrict.csv) reduced Fibonacci 14 allocation
from 1,122,808 to 1,083,544 Haskell bytes per call. The baseline used
829,496. Strict improved the Fibonacci 14 CLI batch from 123.69 to
117.11 ms and slowed Fibonacci GCD from 28.17 to 29.71 ms.

The benchmarks use local GHC -O1 builds. Some builds ran concurrently.
Compare variants within a run. CLI medians include startup, compilation
of the source program and I/O. Each variant occupies each position twice
in the rotating order. Differences of a few percent need replication.

## Isolating branches

[Branch alone](FusionBranch.csv) reduced prepared Fibonacci 14 from
374.49 to 353.66 µs while increasing Haskell allocation from 829,496
to 966,008 bytes. On reverse it allocated 2,338 bytes instead of 258.
The extra 2,080 bytes over 65 branch fusions amount to 32 bytes per
fusion. Fibonacci GCD also added exactly 32 bytes per branch fusion.
This is an observation about this build. Inspect optimized GHC STG to
identify the allocated object before designing more combined opcodes.

| CLI batch | Base ms | Branch ms |
|---|---:|---:|
| Fibonacci 14 | 125.70 | 119.62 |
| Reverse 64 | 65.62 | 66.27 |
| Sum 16 | 26.12 | 25.90 |
| Small GCD | 30.69 | 30.40 |
| Wide GCD | 30.42 | 31.56 |
| Mixed GCD | 24.35 | 24.46 |
| Fibonacci GCD | 28.12 | 28.65 |

The [branch CLI comparison](FusionBranchCLI.csv) used six rounds. No
fusion patch is applied to production.

## Validation and reproduction

The [runner](run-fusion-study.sh) builds each variant from a temporary
source tree. All five passed the arena suite. Each matched the integrated
engine on 12,128 [budget and capacity cases](FusionChecks.hs), including
unlimited execution, forced collection, scratch exhaustion, and budgets
from zero through each test bound. The traces include the returned value
or refusal, serialized output and allocation counters even on failure.
The combined variant also matched 25,136 session records across the four
reclamation policies. The prepared harness compared exact and one-short
instruction budgets and checked instruction, cell, collection and sweep
counts. All 700 timed CLI batches matched interpreter output.

~~~sh
bash experiments/run-fusion-trace.sh
bash experiments/run-fusion-trace.sh combined
bash experiments/run-fusion-study.sh sessions
for mode in check profile cli; do
  bash experiments/run-fusion-study.sh "$mode"
  bash experiments/run-fusion-study.sh "$mode" strict
  bash experiments/run-fusion-study.sh "$mode" branch
done
~~~
