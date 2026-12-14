# Reusing wide division operands

A Euclidean step turns (a,b) into (b,a mod b). After a positive
quotient the divisor and remainder already occupy two scratch banks.
Can the next division skip both arena chain traversals for each operand?

## How often this works

The [probe](ReuseProbe.inc) decoded both banks independently against the
live operands on every hit. Both prototypes agreed record by record.
[Full counts](ReuseCoverage.csv) include mixed widths, skew, small inputs
and exact multiples. Percentages below use **only divisions with two
wide operands** as the denominator. The entire small-number tail of each
GCD is excluded.

| Input bits | Eligible divisions | Hits at 65,536 cells | Hits at 256 cells |
|---|---:|---:|---:|
| 128 | 123,021 | 96.10% | 93.64% |
| 256 | 147,879 | 98.68% | 94.58% |
| 512 | 136,909 | 99.43% | 92.36% |
| 1024 | 112,516 | 99.74% | 86.19% |

At default capacity every opportunity predicted by the Python Euclidean
loop was taken. The first division needs a load, as does the division
after an initial quotient of zero. Collection loses additional hits in
small arenas. Exact multiples produced zero hits in 4,200 eligible calls.
Neither the 60-bit nor the 512-by-32-bit stream entered this path.

## Two implementations

* [Copy](Reuse-copy.patch) moves the previous divisor from B to A and
  the remainder from D to B, then runs the existing division.
* [Rotate](Reuse-rotate.patch) loads B and D on a miss. Division keeps
  the divisor and overwrites the private dividend with the remainder.
  The banks exchange roles at the next hit. C holds at most n−m+1
  quotient digits for n dividend and m divisor digits, so it cannot
  spill into D. The general division still preserves both operands.
* The cold control builds rotate with the divisor key always set to
  zero. This retains the specialized division and forces both loads.

Only flat Compute on an ordinary pair of two limb values can hit. Both
arena addresses must match in order. The keys add two machine words per
arena, plus a third for rotation. They hold no roots. A zero first key
invalidates the entry. Each dispatch, collection and fallback to general
arithmetic clears it. Projections, fuel and compressed constructors can
borrow A. Any future writer of B or D, including a double-width product
in C, must invalidate before writing.

A miss checks both input capacities normally. A hit reuses a previously
loaded divisor and a remainder bounded by that divisor in the same fixed
workspace. The quotient-zero case retains compressed construction and
leaves the entry invalid. For a positive quotient, publish the divisor
address before saving the remainder. This lets any collection during
result allocation invalidate the key even if that address is immediately
recycled. The remainder key is valid only for a wide result. The machine
still saves the remainder, protects it while saving the quotient, then
allocates the pair. Aliases retain the original arena values.

## Measurements

Median microseconds per CLI record including startup, parsing and output.
Each panel rotates three binaries through six rounds for each of two
seeds. The [first GCD panel](ReuseGCDSummary.csv) uses seeds 3 and 4.
The [repeat](ReuseGCDRepeatSummary.csv) and [cold comparison](ReuseColdSummary.csv)
each use seeds 5 and 6. The final column compares medians within the cold
panel alone.

| Bits | Base repeat | Copy repeat | Rotate repeat | Rotate saving vs base | Rotate saving vs cold |
|---|---:|---:|---:|---:|---:|
| 60 | 6.167 | 5.350 | 5.385 | 12.7% | −0.4% |
| 128 | 20.586 | 17.528 | 17.325 | 15.8% | 5.9% |
| 256 | 52.537 | 44.791 | 43.257 | 17.7% | 9.8% |
| 512 | 142.447 | 122.964 | 114.119 | 19.9% | 12.9% |
| 1024 | 418.941 | 362.933 | 334.315 | 20.2% | 16.5% |

Rotate beat baseline in all 96 paired wide batches across the first
panel and repeat. The 60-bit gain is shared by the cold build even
though no wide division runs. Changed code generation elsewhere in
dispatch is a possible explanation. The cold comparison better isolates
reuse, though these are still separately compiled binaries.

[Exact multiples](ReuseExactSummary.csv) took 9.167 µs with rotation
versus 9.050 µs on baseline, a 1.3% slowdown. The nominal 256-bit
dividend here is the product of two 128-bit numbers.

The [list sums](ReuseSumSummary.csv) and [repeat](ReuseSumRepeatSummary.csv)
show a repeatable cost outside division. At 1024 bits rotate lost 23 of
24 paired trials, with median slowdowns of 2.0% and 3.7%. Copy lost
0.6% on the medians in both panels. At 512 bits rotate lost 0.5% and
0.3%. Both variants clear a key on every general arithmetic operation,
but this experiment cannot separate that cost from compiler effects.

[Host allocation](ReuseAllocated.csv) reports rounded bytes per record
from one seed-3 batch per build and stream using +RTS -s, including
startup. For 1024-bit GCD the baseline allocated 2,253,173 bytes, cold
2,190,253, copy 1,849,040 and rotate 1,822,171. Rotation saved 19.1%
against baseline. The arena allocation counts are unchanged in the
differential checks.

## Verification and reproduction

Both prototypes passed the arena suite and matched baseline on 147,614
existing comparison rows and 43,200 [extra cases](../test/arena/ReuseChecks.hs) each.
These include partial address matches, intervening arithmetic, aliases,
multiple rotations, forced collection, tight arenas and insufficient
scratch. The new cases also check successful values against the evaluator.
All 900 timed batches matched Python GCD or sum output. Timing builds
omit the probe. GHC 9.12.4.20261102, -O1, timings pinned to CPU 3.

Run the [script](run-reuse.sh) from the repository root. It applies the
patches to temporary copies and saves raw and summarized CSVs. Set
PYTHON to select a Python 3 executable. Omit REUSE_CPU to run unpinned.

~~~sh
REUSE_CPU=3 bash experiments/run-reuse.sh /tmp/reuse-results
~~~

## Follow-up

[The dispatch study](DivisionPath.md) tested the split and isolated the
wide list slowdown. After the reader integration, the [buffered-input
comparison](BufferedRotation.md) confirmed the wide GCD gains across
link layouts. Rotation is now integrated. The copy variant remains
experimental.
