# Directly metered prediction

**Use the native path for further admission experiments, keeping the
generated core predictor as the authority for ambiguous results.** The
[prototype](DirectPrediction.hs) reads the staged boundary under the
live session lock. The [comparison](DirectStudy.hs) checks all six
fields of the [requirements report](ReservationStudy.md). Production
execution and the CLI are unchanged.

~~~sh
experiments/run-admission-study.sh --direct
experiments/run-admission-study.sh --direct-bit
~~~

The first command builds an experimental copy of Cost.hs with a
64-bit limb counter. The second keeps the original bit counter.
The [runner](run-admission-study.sh) disables the per-instruction
diagnostic increment in the timed arena and keeps its normal instruction
limit. Running it without arguments still performs the admission checks.

## Report agreement

The ordinary native forecast has different staging and bank rules.
Substituting it directly could change the outcome of an inclusive
space check. Instead, walk the same scheduled Branch graph, use the
native instruction and arithmetic charges, and reproduce the portable
seed, input, entry and result allowances. Compute the bank allowance
using the whole result node count. Execution follows only the selected
branches and the actual repeat flags.

For an ordinary result, the generator may retain a description of
the candidate or only of the enclosing result. Calculate the report
both ways. A final direct pair construction preserves both children.
Otherwise return a direct report only if both policies agree. If they
differ, use the generated core report. A numeric result has a single
split rule. The decision uses the plan and boundary alone.

* All 59 fixture records and 105 additional records covering mixed
  trees, wide carries, sharing, nested repeats and the six intrinsics
  agreed directly on work, space, instructions, fresh cells, capacity
  and bank width.
* Four additional wide-result cases deliberately exercised fallback.
  Both projection cases needed the whole result. Both conditional
  cases used the candidate. The checks require the core result to
  match one of the two computed alternatives.
* These checks establish agreement on the sample. The native path
  and the generator share lowering and cost conventions. A general
  equivalence argument still needs to cover the descriptions at all
  control-flow joins, especially fuel and child information.

## Prediction limits

The direct meter has its own units. One unit is spent for each decoded
value and each limb read, each visit in a size traversal, each simulated
instruction including halt, and each ordinary operand spine link scanned
during primitive preflight. Before adding a prefix to an ordinary value,
reserve one unit per link to be constructed. This check precedes the
primitive call, since one instruction can request arbitrarily many
cells. Repeated edges are charged independently. A 1,024-bit ceiling
applies to decoded numerals, checked arithmetic results, operand lengths
and measured node counts. A cutoff returns no demand. It never starts
a second prediction automatically.

Each of the 168 records completed at its exact native allowance and
stopped at one unit less. A separate one-unit refusal at the session
hook rolled back before retrying the record. All retries produced the
expected output. Controls also interrupted a loop with 10^18 fuel,
a single addition requesting 10^18 ordinary cells, and traversal of an
exponentially shared result. A 1,025-bit input hit the width ceiling.

The meter controls potentially unbounded traversals. It does not charge
each host allocation, frame setup, arithmetic digit operation or repeated
internal scan separately. The prototype materializes host values and
uses a boxed frame and recursive decoding. No GHC heap or stack bound
has been established. The [admission study's](AdmissionStudy.md) array
allowance does not include these costs. A fallback also requires its
own scratch reservation and instruction allowance. Native fuel and core
ticks cannot be exchanged one for one.

## Elapsed time

[Word-count measurements](DirectStudy.csv) and
[bit-count control](DirectBitStudy.csv) report nanoseconds per prediction.
Each row uses five batches in alternating order, with 3 to 100 calls per
batch. The value is the median batch time divided by repetitions.
Both routes see the same staged record. The core path includes copying,
reclamation, arena dispatch and report decoding. The hybrid path includes
native decoding and metering plus the complete core path when required.
Setup, compilation, input parsing, the actual step and output are outside
the timer. These are warm repeated calls on one machine.

| Sample | Records | Median core | Median hybrid | Median per-record speedup |
|---|---:|---:|---:|---:|
| Fixture histories | 59 | 15.10 µs | 2.05 µs | 7.62× |
| All records | 168 | 10.43 µs | 0.84 µs | 11.68× |

The experimental native route was faster on all 164 direct cases.
Fallback cost 9–16% above core alone on the four targeted cases.
Speedups are medians of individual ratios. They do not describe
end-to-end execution or the cost of compiling a predictor.

The original counter recursively divides by two to find the bit length.
Above the immediate threshold the new counter shifts right by 64 until
zero. The number of shifts is exactly the previous rounded-up word
count. The threshold remains 2^63. This improved the wide-14 prediction
from 32.20 µs to 1.20 µs and removed all 32 direct slowdowns observed
in the control. Both variants took the same routes and reported the
same capacities, widths, step instructions and native fuel.

## Recommendation

First isolate the limb-count change in the native estimator and test
it against the old rule independently. Before enabling direct admission,
bound the native working storage and validate report agreement on
generated graphs. Keep incomplete prediction distinct from rejection
by a completed report. A later optimization could share the compiler's
terminal staging decision with the native path, eliminating the cost
of preparing and reserving a second predictor for ambiguous cases.

The [fixed workspace experiment](PredictionMemory.md) tests reuse
of the core predictor's arena and measures both native paths together.
