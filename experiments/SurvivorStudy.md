# Predicting space with collection

**Summing live roots recovered all four workloads previously declined
at the default capacity.** At 512 cells the sum still declined all
eight generated cost programs. Tracking shared references recovered
all eight. These are experimental cell checks for the existing 13
workloads. They do not establish physical memory or time guarantees.

| Sufficient cell check | At 512 cells | At 65,536 cells |
|---|---:|---:|
| [Cumulative allocation](PredictionStudy.md) | 4/13 | 9/13 |
| Also allow collection using root sums | 5/13 | 13/13 |
| Also allow collection tracking shared references | 13/13 | 13/13 |

For the four previously declined cases, [measured results](SurvivorStudy.csv)
show why the distinction matters. The first three columns count
sufficient session cells. The last counts actual dispatch collections
at the default capacity, which also matched the sharing-aware upper
bound in each of these four runs.

| Program | Cumulative | Root sum | Sharing | Collections |
|---|---:|---:|---:|---:|
| 100,000 temporary pairs | 100,003 | 3 | 3 | 1 |
| Sum 32, reference predictor | 169,002 | 5,129 | 348 | 2 |
| Fibonacci 7, reference predictor | 341,545 | 3,365 | 307 | 5 |
| Fibonacci 7, digits predictor | 97,668 | 3,375 | 309 | 1 |

A successful capacity check still leaves a time question. For example,
in 512 cells the reference Fibonacci predictor collected 1,053 times.
The bound allowed 1,656 collections and 2,694,312 structural work units.
The probe counted 1,265,983 units. The per-pass worst case can recur in
the bound even when most collections encounter fewer survivors.

## Derivation

[SurvivorPrediction](SurvivorPrediction.hs) follows the same exact
branches, repeat trips and Reuse slots as the [first predictor](ArenaPrediction.hs).
The physical frame maps come from [Roots.programWith](../arena/Backend/Arena/Roots.hs).
Only potential allocations contribute to the peak. At an instruction
with a positive attempt bound a, include

* references in the entry map and all active fuels,
* the next loop state during a continuing back edge, with the current
  fuel still live,
* the pinned old state and its exact size, counted separately even
  if already reachable, and
* up to a − 1 cells created earlier in this instruction.

The last term covers partially constructed limb chains, copied prefixes
and a saved remainder while the quotient is built. Any older operand
they reference is already reachable from the entry roots. This relies
on the current dispatcher's allocation order and temporary root protocol.
Recheck it when adding a new primitive or changing an allocation site.

Let L be the maximum of these bounds. If dispatch can allocate, L + 1
cells suffice for a free slot after every OnFull collection. Induct on
attempts. Either the next slot is available or tracing leaves at least
one free. Insert L together with the initial occupancy and cumulative
attempt bounds into the [collection rule](PauseStudy.md) to bound passes
and structural work. The inputs are computed from the plan and logical
boundary, independently of the probe.

Host staging has its own floor. Include seed and input counting peaks
and full initial occupancy, including hidden input limbs. If splitting
or counting may allocate, also allow the pinned roots, whole result,
split allocations and all temporary next-state count limbs together.
Deferred can reclaim and retry those two pure phases. Take the larger
of the host floor and the dispatch requirement, then the smaller of
that sufficient bound and the original cumulative one. Keep the original
instruction, arithmetic and output checks. Parsing resources remain
separate host limits.

## Three ways to count roots

1. **Sum** caches unshared physical sizes and adds them for each root.
   It can charge the same list many times.
2. **Union** assigns distinct labels to pair and limb occurrences.
   Constructing an ordinary pair retains its children's labels.
   Projections and moves preserve references. Union the reachable labels
   across roots at each potential allocation. The input and primitive
   results are expanded independently, so the estimate does not rely
   on implicit sharing or preserved suffixes. Logical equality alone
   never merges cells.
3. **Trace** uses the same reference identities with a mutable visit
   mark per pair or whole numeral chain. A limb suffix cannot be exposed
   independently by this machine. Skip traversal when the root sum plus
   other charges cannot increase the previous peak. Otherwise mark each
   reachable description once with a fresh epoch. This avoids storing
   sets at each node. It still walks the live graph repeatedly.

The two sharing methods agreed on every tested peak. On the 13 benchmark
rows they matched the largest survivor count observed under forced
collection. These rows start at zero state. The separate charges for
pinning, hidden sharing, reused primitive results and partial allocations
can make the bounds conservative in general.

## Checks and a correction

The [driver](SurvivorStudy.hs) tests 5,361 additional cases across
three seeds, including nonzero pinned trees, wide counts, mixed
arithmetic, nested loops, wide fuel and staging after temporary
allocations. It runs seeded sessions at the predicted cell capacity
with OnFull and with collection before every allocation. It separately
probes dispatch with pinned roots, checking the survivor peak under
forced collection, then pass counts and work under OnFull. It repeats
the OnFull probe at both comparison capacities for benchmark rows.
These probes use canonical serialized inputs and count dispatch GC
only. Session checks also allow up to four Deferred host passes.

The stress run exposed an underestimated host scratch width in the
first prototype. At zero state, take input (2^63 − 1, 2^63 − 1).
Its node count is 2^64 − 1. Building the size pair compresses it to
2^64, requiring two words even when the step adds the two operands
and only needs one word for its answer. The corrected envelope includes
all boundary constructor widths. [PredictionStudy](PredictionStudy.hs)
now checks this case directly.

## Prediction overhead and recommendation

The [follow-up study](WindowStudy.md) tests the capacity threshold
suggested below. Occasional tracing was faster than summing roots at
every allocation on the workloads needing a second check.

[CPU and allocation measurements](SurvivorTiming.csv) compare individual
Haskell passes on a prepared graph. The baseline computes the cumulative
dispatch estimate. Each additional column times a separate survivor
forecast. The study uses five warmed batches and reports the median
CPU time per call and cumulative GHC allocation from that batch. These
are local measurements, subject to machine load. They exclude session
execution, the host envelope and compilation. Allocated bytes measure
churn across a pass, not peak memory.

| Program | Baseline | Sum | Trace | Union |
|---|---:|---:|---:|---:|
| Reverse 64, step | 12.5 µs | 18.1 µs | 111 µs | 177 µs |
| Reverse 64, reference predictor | 4.14 ms | 15.9 ms | 66.4 ms | 250 ms |
| Sum 32, reference predictor | 19.4 ms | 122 ms | 423 ms | 1,688 ms |

For the last row even Trace allocated 2.73 GB cumulatively. A small
execution heap does not imply a cheap predictor. In particular these
experiments expand initial trees and primitive results, use finite Haskell
containers, and have no independent bound on the cost of prediction.

**Keep cumulative allocation first. Try Sum when that fails, then
Trace only when tighter space or collection work bounds matter.**
Retain Union as a differential oracle. Running all three checks on every
record would impose substantial overhead. For a portable implementation,
start by translating the cumulative and root sum rules. Their counters
and tree sizes can be expressed without mutable marks. Separately test
whether a capacity-specific threshold can avoid most graph walks when
a precise peak is unnecessary. Any such shortcut must still supply a
sound survivor bound for collection work.

No production model, CLI flags or defaults changed. A portable predictor,
a complete time model and physical conversion constants are still open.

## Reproduction

~~~sh
sh experiments/run-survivor-study.sh > /tmp/survivors.csv
diff -u experiments/SurvivorStudy.csv /tmp/survivors.csv
sh experiments/run-survivor-study.sh timing > /tmp/timing.csv
sh experiments/run-prediction-study.sh > /tmp/predictions.csv
diff -u experiments/PredictionStudy.csv /tmp/predictions.csv
~~~
