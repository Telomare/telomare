# Native resource descriptions

**Recommendation** — pursue a native host path for known steps. Retain the
portable predictor as the executable specification and use it for saved
predictor files. Before enabling the fast path, share the static decisions
between the two implementations and test them together in CI.

## Results

The [previous study](PredictionPerformance.md) found that prediction spent
roughly 929 times the CPU of executing a recursive step. On the same 44
recursive workload, model and size combinations, computing descriptions
directly in Haskell reduced warm prediction CPU by a median factor of
**60.0** (range 53.1–69.3) and cumulative allocation by **11.9**
(range 10.7–13.2). Every recursive row cleared both tenfold targets.
Comparing native CPU with the earlier run's execution times suggests a
remaining median overhead of about 15 times. That comparison spans runs.

| Step | Model | Portable CPU | Native CPU | Portable MB | Native MB |
|---|---|---:|---:|---:|---:|
| Reverse 256 | digits | 16.25 ms | 0.268 ms | 33.78 | 2.94 |
| Reverse 256 | reference | 17.02 ms | 0.262 ms | 34.93 | 2.94 |
| Sum 128 | digits | 28.00 ms | 0.491 ms | 58.70 | 4.94 |
| Sum 128 | reference | 232.10 ms | 4.096 ms | 475.48 | 42.97 |
| GCD of 144 and 89 | digits | 0.854 ms | 0.016 ms | 1.75 | 0.155 |
| Fibonacci 11 | reference | 515.59 ms | 9.498 ms | 1,064.86 | 96.50 |

A fresh predictor plus its first report for digits reverse at 256 took
46.74 ms and allocated 132 MB on the portable path. Native took 0.307 ms
and allocated 2.97 MB. This includes generation and preparation from an
already compiled step. Each first-call measurement is a single sample in a
running process. Compiler caches and shared library constants may be warm.

The 20 constant-step controls are excluded from the recursive summary.
Ignoring 65,536 ones under digits still took 500 µs versus 722 µs portable.
Ignoring the compressed numeral with the same logical size took 0.276 µs
versus 8.39 µs. Both paths walk ordinary pairs to obtain initial storage.
Collecting storage while annotating a boundary could eliminate that second
walk. Prediction still follows recursive control, including both branches
of Fibonacci. Its peak storage estimates remain just as loose as before.

## What changed in the experiment

[NativePrediction.hs](NativePrediction.hs) maps a step to a reusable
Haskell function over descriptions. Each description holds the value,
maximum spine width, four storage caps and optional child descriptions.
The host uses natural arithmetic, deriving digit counts from width when
needed. It preserves the portable prefix approximation for ambiguous
numerals, including when the host representation reveals the exact answer.
It reuses the library matcher, primitive semantics, loop masks and group
inference. Repeat carries the same time, peak and allocation accumulators.

The native path assumes canonical values and truthful size annotations
supplied by the host. In particular it traverses the entire input for
initial storage. The portable helper has explicit fuel and can behave
differently on malformed boundaries. No saved predictor is replaced on
the strength of metadata. The experiment changes no production behavior.

## Checks and reproduction

Run from the project root in the GHC environment.

```sh
sh experiments/run-native-prediction.sh > native.csv
```

[NativeStudy.hs](NativeStudy.hs) uses the [original harness](PredictionPerformance.hs)
and compiles both paths from source with GHC 9.12.4.20261102 and -O1.
[Recorded CSV](NativeStudy.csv) reports CPU nanoseconds and cumulative
RTS allocation bytes per call. Warm values use the median CPU batch of
five and that batch's allocation, with inputs built outside timing.
Both paths decode the standard report. Portable uses preparePredictor,
including existing host scan shortcuts. MB are decimal. Allocation does
not establish peak residency.

All 1,508 paired checks matched as complete encoded values, covering
both standard and allocation layouts.

* 128 checks use all 64 original cases in both layouts.
* 180 use reverse on 15 inputs and three states under both models and
  layouts. These cover compressed tails, mixed trees and nonempty states.
* 1,200 exercise all six digits primitives over 100 argument pairs in
  both layouts, with projections and reconstruction after each operation.

These checks establish agreement on sampled reports. Internal descriptions
can differ without changing a final bound. The original study separately
checked standard reports against the exact cost machine.

## Integration risks and next step

The prototype duplicates pricing and transfer formulas from Core.CostProgram.
A change to one could silently invalidate agreement. First extract a shared
step traversal that selects primitives and attaches each repeat's mask and
group plan. Keep portable emission and native evaluation separate consumers.
Add generated small terms, nested loops, and long-running residency tests
to the differential suite. Compare intermediate fresh peaks as well as both
public schemas. Require agreement before switching the host for known steps.
Keep explicit evaluation of arbitrary core predictors on its current path.
