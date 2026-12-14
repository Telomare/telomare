# Deriving both child descriptions from a left scan

**Use PrefixLeft as the experimental baseline.** Among 59 workloads
it reduced predictor dispatch on 28 and tied [ShortSide](RightStudy.md)
on 31. Peak live cells fell on 24 and tied on 35. These results cover
the tested inputs only. The production engines and admission rules
are unchanged.

## Measurements

The [benchmark](PrefixStudy.csv) counts executed predictor instructions
at capacity 65,536 with a 32-cell allowance. Peak cells use collection
at [every allocation](PrefixSpace.csv).

| Input | ShortSide | PrefixLeft | Dispatch saved | Peak cells before → after |
|---|---:|---:|---:|---:|
| Reverse 16 | 162,861 | 108,189 | 33.6% | 191 → 146 |
| Sum 12 | 237,071 | 125,386 | 47.1% | 233 → 201 |
| Fibonacci 7 | 309,342 | 160,259 | 48.2% | 209 → 192 |

On reverse 16 fresh cells fell from 36,015 to 22,872 and collections
at 4,096 cells fell from nine to five. Its printed predictor grew from
44,399 to 46,032 bytes, while the prepared tape shrank slightly from
6,958 to 6,916 instructions.

The [local CPU sample](PrefixTiming.csv) shows warmed arena execution
going from 2.06 to 1.39 ms on reverse 16, 3.13 to 1.73 ms on sum 12,
and 4.66 to 2.62 ms on Fibonacci 7. Generation, printing, parsing and
preparation still took about 367 ms for Fibonacci 7. These timing
samples vary with machine load and reuse matters.

## How the descriptions are computed

The [generator](BlockPrediction.hs) retains the existing branch demand
analysis. At a site selected for a joint survey, it measures the left
child and uses the existing parent description to derive the right.
Sites needing just the right child retain ShortSide.

* Right node count is the parent node count minus the root and the
  left count. Right spine length and ordinary prefix each drop one
  from the corresponding parent field. Subtraction saturates at zero.
* For an ordinary parent, right storage is parent storage minus one
  pair cell and left storage. This identity applies to the unshared
  forecast. For a compressed parent, recompute the width of the
  decremented numeral. Decrementing can cross a limb boundary.
* If the two child spine lengths already account for every node below
  the root, both children are numeric and no scan is necessary.
* Otherwise the scan counts nodes and cells for the left child only.
  A flag distinguishes its main spine from nested spines. Following
  a tail preserves the flag and entering a head clears it. A nonzero
  head on the main spine adds the current link and any deferred zero
  heads to the prefix. A final compressed suffix contributes no prefix.

The scan can still inspect the right subtree to discover how many
nodes remain unaccounted for. It stops as soon as all left spines
finish. No right storage or prefix accumulator is needed. Using the
parent's fields can keep earlier work live, so a general speedup
does not follow from the identities alone.

## Alternatives

| Input | ShortSide | CountLeft | PrefixLeft | NumericTail |
|---|---:|---:|---:|---:|
| Reverse 16 | 162,861 | 137,255 | 108,189 | 107,754 |
| Sum 12 | 237,071 | 181,395 | 125,386 | 125,225 |
| Fibonacci 7 | 309,342 | 228,413 | 160,259 | 160,817 |
| 96-link head, numeric tail | 24,181 | 20,932 | 23,385 | 20,938 |
| Small head | 6,541 | 5,171 | 3,224 | 3,228 |
| Small tail | 6,664 | 7,690 | 6,434 | 6,438 |
| Six alternating swaps | 25,378 | 18,669 | 14,782 | 12,853 |

CountLeft uses the previous left projection, which can require a
suffix count followed by a storage survey. PrefixLeft combines these.
NumericTail adds a separate path when the right prefix is zero.
The right count then equals its spine length, so a plain left survey
suffices. That helps some asymmetric inputs but adds 491 instructions
to the reverse tape, 980 to sum and 734 to Fibonacci relative to
PrefixLeft. The small dispatch differences on the compiled examples
favor keeping the simpler baseline.

## Checks and next experiment

The [driver](PrefixStudy.hs) verifies 7,530 left descriptions, including
all trees through nine nodes, deferred zero runs, nested trees and
wide numerals. It checks node count, storage and prefix after printing
and parsing the helper. The three new modes passed 8,622 serialized
repeat comparisons. The 236 benchmark rows include zero and compressed
parents, limb transitions, branches and nested projections. All 220
[profile totals](PrefixProfile.csv) matched benchmark dispatch.

Reverse 16 still spends 78,693 instructions at a single prefix scan
site across 16 calls. That is 73% of its total. Next, trace which
description is lost there across iterations. Check whether retaining
the relevant child through the loop's conditional return avoids
rescanning it, and measure the resulting peak storage.

~~~sh
sh experiments/run-prefix-study.sh > /tmp/prefix.csv
diff -u experiments/PrefixStudy.csv /tmp/prefix.csv
sh experiments/run-prefix-study.sh profile > /tmp/prefix-profile.csv
diff -u experiments/PrefixProfile.csv /tmp/prefix-profile.csv
sh experiments/run-prefix-study.sh space > /tmp/prefix-space.csv
diff -u experiments/PrefixSpace.csv /tmp/prefix-space.csv
sh experiments/run-prefix-study.sh timing > /tmp/prefix-timing.csv
~~~

The [conditional return study](ReturnStudy.md) traces this scan and tests carrying both child descriptions through the join.
