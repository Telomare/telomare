# Batching exact arithmetic results

**Keep arithmetic batching experimental.** The fastest GCD candidate
consistently slowed short division loops. The [loader study](LoadBank.md) profiles the
counting pass in loadBank, which traverses a chain before loading it.

The baseline includes [bounded loop fuel](FuelBatch.md). The [two-limb
candidate](ResultBatch-multi.patch) also batches multi-limb values saved
from arithmetic scratch banks. The [four-limb candidate](ResultBatch-long.patch)
uses the same code with a higher threshold. A [third candidate](ResultBatch-keep.patch)
also starts at four limbs and retains the existing workspace save function
for short results. All three are experimental.

## End-to-end results

Median microseconds per record on the second GCD trial. Savings compare
the two-limb candidate with the integrated baseline.

| Bits | Base | Two limbs | Four limbs | First saving | Repeat saving |
|---|---:|---:|---:|---:|---:|
| 60 | 6.09 | 6.13 | 6.09 | — | −0.7% |
| 128 | 20.39 | 20.39 | 20.97 | −0.6% | 0.0% |
| 256 | 51.57 | 51.37 | 52.56 | 0.9% | 0.4% |
| 512 | 140.82 | 137.96 | 139.83 | 1.9% | 2.0% |
| 1,024 | 413.88 | 399.36 | 401.21 | 3.4% | 3.5% |

Across the [first](ResultBatchSummary.csv) and [second](ResultBatchRepeatSummary.csv)
GCD trials, the two-limb variant beat base in 45 of 48 paired rounds
at 512 and 1,024 bits. Waiting for four limbs lost time at 128 and
256 bits in both trials. The [list sum control](ResultBatchSumSummary.csv)
showed no consistent benefit. The two-limb change ranged from 1.4%
slower to 0.2% faster including parsing and printing. Each record
contained 32 random numbers of the stated width.

The third candidate slowed GCD at all four wide input sizes in both
the [first comparison](ResultBatchKeepSummary.csv) and the
[repeat](ResultBatchKeepRepeatSummary.csv), by 2.4–5.3%. Its
[sum results](ResultBatchKeepSumSummary.csv) were close to baseline.
The two-limb candidate continued to save 2.8–3.5% on 1,024-bit GCD.

## Short results are the limiting case

In the [prepared loops](ResultBatchPrepared.csv), the two-limb threshold
increased the time for 256 divisions by one at width two from 36.11 to
41.33 microseconds, even as host allocation fell from 215,371 to 196,939
bytes. Across widths two and three, the slowdown was 14–16% in the first
run and 16% in the [second run](ResultBatchKeepPrepared.csv). In contrast,
16-limb division saved 5–7% and 16-limb multiplication saved about 11%.
Keeping the original short-result function still requires an extra size
check and did not recover short-division performance. These measurements
do not isolate whether the check, code layout or compiler specialization
caused the regression.

## Mechanism

Both paths use one inlined allocation loop. The fuel path supplies
all-ones payloads under its existing proof. The new path reads the exact
low and high 32-bit digits of each limb from the bank, using zero for
the missing high digit of an odd-length result. It emits low limbs first
so links point from high to low, just as in the original allocator.
Immediate values still bypass allocation. The original workspace save
interface remains available to callers that provide a single-cell writer.

The batch must fit without collection. Otherwise the original per-limb
writer handles partial allocation, collection, root protection and
failure. Forced collection and indexed heaps always use that path.
The change covers every saveBank caller, including parsing and staging.
It leaves the ordering of remainder and quotient saves intact.

## Checks and reproduction

Each build passed the arena suite. Each candidate matched the integrated
baseline on all 147,614 trace rows, including 43,740 primitive cases,
90,554 fuel, session, budget and limb comparisons and 13,320
[new arithmetic cases](ResultBatchChecks.hs). Successful arithmetic values
also matched primVal. The new cases cover partially filled top limbs,
products spanning two banks, carry growth, odd and even digit counts,
scratch refusal and capacities around the point where the remainder
fits but the quotient requires collection.

The [prepared harness](ResultBatchStudy.hs) runs 256 operations per step
with immediate fuel and a wide state. The other operand is one. Division
keeps the quotient. These loops emphasize result storage. They do not
represent the arithmetic cost of multiplying or dividing two large
operands. The harness checks exact instruction limits, validates the
output and excludes input parsing and collection from the flat timer.
The first seven fields of every row matched across builds, including
instruction counts, allocated pairs and limbs, collections and swept slots.

All 1,008 CLI batches matched the independent reference output.
The [CLI driver](FuelBatch.py) rotates engine order through six rounds
per seed and reverses rotation for the second seed. GCD uses seeds 3
and 4 in the first trial and 5 and 6 in the repeat. Sums use seeds 3
and 4. Each comparison uses the same files for all engines. Python
computes expected output with math.gcd or sum independently of the
language implementation. Input generation and verification are outside
the timed interval. All builds used GHC 9.12.4.20261102 at -O1.

Run from the repository root with GHC, patch and Python 3.10 or newer.
Set PYTHON if the interpreter is outside PATH. Omit FUEL_CPU for default
affinity. All patches apply independently to temporary copies of the
integrated fuel backend. The optional directory argument saves the data.

~~~sh
FUEL_CPU=3 bash experiments/run-result-batch.sh /tmp/result-batch
~~~
