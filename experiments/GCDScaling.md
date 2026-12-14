# Why wide GCD slows down in the arena

See [wide fuel batching](FuelBatch.md) for the follow-up experiments that preserve resource accounting.

**Investigate a bounded representation of loop fuel first.** The GCD
operands shrink while the loop counter stays as wide as its initial
value. Every continuing iteration reads the entire counter and constructs
a fresh chain of 64-bit limbs. At 1,024 bits this accounts for 9,596
cell installations per record on average. Eliminating that work in a
measurement build saved 28% of end-to-end time.

## End-to-end control

The control replaces a wide numeric fuel value at loop entry with the
largest immediate numeral, 2⁶³−1. It leaves immediate and ordinary pair
fuel alone. Both the original counter and its replacement exceed the
number of loop iterations possible in these bounded runs. The value is
private to the loop driver. Arithmetic still sees the original operands.

Median microseconds per CLI record across 12 batches per engine

| Bits | Euclid steps | Fuel limbs built | Arena | Control | Digits interpreter | Time saved |
|---|---:|---:|---:|---:|---:|---:|
| 128 | 75.2 | 150 | 20.70 | 17.97 | 14.05 | 13.2% |
| 256 | 150.7 | 603 | 54.63 | 44.85 | 28.35 | 17.9% |
| 512 | 300.5 | 2,404 | 155.19 | 118.41 | 58.52 | 23.7% |
| 1,024 | 599.8 | 9,596 | 471.04 | 339.61 | 122.15 | 27.9% |

The [control](GCDFuelSummary.csv) won all 48 paired rounds. Steps and
limbs are means from the profiled seed. The timings include both seeds.
Doubling input width roughly doubles the step count and doubles the limb
count per decrement on these streams. The control still took 2.78 times
the interpreter's time at 1,024 bits.

**This control changes observable resource use.** It removes roots,
scratch checks and allocations. That can change collection timing,
statistics and refusals. The temporary edit applies only to a benchmark
binary. It would also be unsound to cap an unbounded execution this way.
A production design should restrict the shortcut to dispatch with a
known instruction budget, handle wide suffixes reached from ordinary
fuel, and reconcile the changed allocation and failure behavior with
arena predictions and tests. Keep the current implementation until that
contract is settled.

## Profile by width

Percentage of samples under record processing in the [arena profile](GCDScaling.csv).
The first two rows separate predecessor work from installation of the
cells it produces. Bank reads and writes exclude cell installation.
Rows are disjoint and omit smaller categories.

| Phase | 128 | 256 | 512 | 1,024 |
|---|---:|---:|---:|---:|
| Wide predecessor | 11.4 | 15.4 | 19.9 | 24.0 |
| Installing predecessor cells | 4.0 | 5.0 | 7.2 | 9.0 |
| Loading and saving arithmetic banks | 13.3 | 17.0 | 19.8 | 21.6 |
| Installing saved arithmetic limbs | 2.1 | 3.5 | 4.1 | 4.4 |
| Division | 9.3 | 12.5 | 14.6 | 16.6 |
| Collection | 4.8 | 5.4 | 5.2 | 5.6 |
| Other dispatch excluding cell installation | 30.5 | 21.5 | 15.3 | 8.9 |

The [control profile](GCDScalingCapped.csv) isolates fuel from other
uses of predecessor. At 1,024 bits, calls to wideTail fell from 600.23
to 0.47 per record. Associated cell installations fell from 9,603.68
to 7.52. The difference exactly matches 599.76 steps times 16 limbs.
At every width the control preserves counts for arithmetic loads,
saves, division and arithmetic result installation.

The next target is arithmetic transfer. In the 1,024-bit control,
loading and saving banks together account for 33.3% of samples, with
another 8.3% installing result limbs and 25.2% dividing. The current
loadBank counts the full linked chain before traversing it again to fill
scratch. A useful next experiment would measure eliminating the counting
pass while preserving scratch capacity checks and canonical digit order.

## Prepared execution

The [prepared benchmark](GCDPrepared.csv) selects the upper median by
Euclidean step count for each width. With parsing and reclamation outside
the dispatch timer and no collection during dispatch, the 1,024-bit case
fell from 373.72 to 266.83 microseconds. Both versions executed 7,834
instructions and allocated 2,405 pairs. Limb allocations fell from 14,782
to 5,166. Host allocation fell from 1,907,304 to 1,676,520 bytes.
The harness checks exact instruction limits and refusal one instruction
short. These four individual cases provide a cross-check on the streams.

## Reproduction

The [driver](GCDScaling.py) uses the [varied input generator](WideStreams.py)
with independent equal-width operands. GHC 9.12.4.20261102 at -O1 produced
the binaries. Profiling uses top-level cost centres and seed 3. The driver
credits self ticks once by call stack. Profiling can change generated code,
so the wall times come from separate uninstrumented builds.

The [144 timed CLI batches](GCDFuelCLI.csv) rotate engine order, reversing
direction for seed 4. Each batch repeats its generated stream twice.
Every timed and profiled output was checked against Python's math.gcd.
The driver also verifies the observed reduction in fuel cells against
an independent Euclidean step count.

From the repository root, use GHC with profiling libraries and Python 3.
SCALING_CPU selects an available logical CPU for the CLI comparison.
Omit it to use the default affinity. Set PYTHON to the interpreter path
if needed. The optional directory argument retains the five CSVs.

~~~sh
SCALING_CPU=3 bash experiments/run-gcd-scaling.sh /tmp/gcd-results
~~~
