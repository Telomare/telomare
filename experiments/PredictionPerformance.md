# What does prediction cost the host?

For the 44 recursive cases sampled, a prepared standard report took **762–1,011
times** the CPU of evaluating the same step directly (median 929 times).
The median ratio for cumulative heap allocation was 359 times. Both medians
give each workload, model and input combination one vote. The other 20 cases
isolate the cost of ignoring input and are excluded from those ratios.

## Selected results

Times are host CPU per call. Each of the last two columns gives the reported
upper bound divided by the exact modeled quantity. The modeled units depend
on the selected backend.

| Step | Model | Execute µs | Predict ms | Time ratio | Peak storage ratio |
|---|---|---:|---:|---:|---:|
| Reverse 256 ones | digits | 17.8 | 16.1 | 1.37 | 1.00 |
| Sum 128 ones | digits | 35.0 | 27.8 | 1.25 | 1.70 |
| Sum 128 ones | reference | 224.9 | 226.3 | 1.45 | 3.72 |
| GCD of 144 and 89 | digits | 1.09 | 0.85 | 1.20 | 1.60 |
| GCD of 144 and 89 | reference | 28.0 | 28.3 | 1.42 | 1.92 |
| Fibonacci 11 | digits | 107.8 | 82.2 | 1.16 | 6.30 |
| Fibonacci 11 | reference | 526.5 | 514.6 | 1.08 | 169.71 |

* **Growth follows execution closely on these recursive steps.** Doubling
  reverse from 128 to 256 roughly doubled both times. Doubling reference
  sum from 64 to 128 multiplied both by about 3.4. For reference Fibonacci
  from 7 to 11 both grew about elevenfold. The translation follows the
  actual computation and maintains descriptions with core operations.
  These measurements do not isolate which operations dominate.
* **Even a constant step can have growing prediction cost.** For the digits
  model, increasing a list from 32 to 65,536 ones took prediction from
  6 to 734 µs. A numeral of equal logical node count at each size took
  6 to 8 µs. The host initial storage scan walks ordinary pairs and
  handles a compressed numeral directly. Execution ignores the input
  entirely and is near the harness floor. Constructing the boundary itself
  already traverses the input and is excluded here.
* **Peak precision needs a separate investigation.** Reference Fibonacci's
  peak bound grew from 788 to 14,086 as n rose from 7 to 11. Measured
  peak grew from 48 to 83. This warrants tracing what the predictor retains
  across sibling calls before changing any release rule.
* **Allocation and residency differ substantially.** The warm reference
  Fibonacci prediction at 11 allocated 1.065 GB cumulatively. A separate
  cold process peaked at 13.54 MB of sampled live Haskell heap versus
  0.12 MB for execution. For digits reverse the corresponding figures
  were 33.78 MB cumulative and 1.95 versus 0.12 MB live. The ignored list
  reached 2.67 MB in both processes, illustrating the shared input cost.

## Next experiment

Prototype a host evaluator for the existing description operations, starting
with reverse. Compute widths, caps and child descriptions directly in Haskell
and compare the entire decoded report with the portable predictor. Keep the
portable code as the oracle and fallback. Include compressed numerals, mixed
trees and nonempty states to catch representation and ownership mistakes.
Measure both preparation and steady-state costs. A useful first milestone
would be a tenfold reduction in CPU and allocation with identical reports.
The observed gap is large enough that even this would leave substantial work.

This tests a cost common to all four recursive programs. A recurrence for
reverse could skip its loop but would still have to account for initial
storage. A later experiment could collect storage alongside node counts
when the host constructs a boundary. A host prediction limit can independently
protect responsiveness if interruption returns inconclusive as in §15.5.

## Reproduction

Run from the repository root with the project's GHC environment.

```sh
sh experiments/run-prediction-performance.sh > warm.csv
sh experiments/run-prediction-performance.sh heap > heap.csv
```

Recorded with GHC 9.12.4.20261102 using the offline Cabal library and an
-O1 driver. See [warm samples](PredictionPerformance.csv),
[cold heap samples](PredictionHeap.csv) and [driver](PredictionPerformance.hs).
The state is zero. For reverse and sum, n counts list elements. For GCD the
pair is (F_n, F_(n-1)). Fibonacci takes n directly. The two constant steps
return (0,0) on a list of n ones or the numeral 2n.

The driver prepares the boundary, warms each function, then chooses a batch
size targeting 5 ms with a cap of 200,000 calls. An opaque IORef read per
call prevents reuse of a computed result. Values have strict children and
both decoded bounds are forced. Each row records the median CPU batch of
five and its RTS allocated bytes per call. Forced collections bracket each
batch outside timing. Allocation includes small measurement overhead.
Natural collections during a batch count toward CPU. Timings exclude
parsing, preparation, I/O and rendering. Each row separately checks the
execution result and both inequalities against Core.Cost.measure.
All 64 passed. This is finite coverage, without a general soundness claim.

Heap mode starts a fresh process per operation at the largest sampled size.
It records RTS max_live_bytes with one generation and a 256 KiB nursery,
including compilation, preparation, input and one call. Collections sample
live heap and can miss transient peaks. These figures exclude other process
memory and cannot establish an incremental warm peak or an RSS limit.
