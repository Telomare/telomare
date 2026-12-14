# Recognizing numeric list heads across iterations

**Use QuickHeads for the next reverse experiment and keep CellHeads as
the low-cost comparison.** QuickHeads cut predictor dispatch by 63%
on reverse 32 and 20% on sum 12 relative to [RelayBuilt](ReturnStudy.md).
Across 79 workloads it improved 21, tied 37 and regressed on 21.
The largest relative regression was 4.1% on a short mixed list.
CellHeads improved 19, tied 38 and regressed on 22, each by less than
0.5%. These are experimental generator modes. Production is unchanged.

## What the predictor learns

When splitting a pair, the predictor knows the parent's exact logical
node count, spine length, ordinary prefix length and storage. It needs
the head's description to derive the tail's by subtraction. A numeric
head has zero ordinary prefix, as many nodes as its spine length, and
storage determined by its width. This avoids a general prefix scan.
The [generator](BlockPrediction.hs) tests five ways of learning this.

* CellHeads checks whether storage equals ordinary prefix length at
  each split. Every ordinary link costs one cell, leaving no room for
  a nested pair or a charged numeral. This is sufficient even with
  zero heads. Excess storage is inconclusive.
* LoopHeads checks this equality once on the seed's left child when
  available and the loop preserves the property. It misses the chance
  to recover after dropping a nested head.
* ScanHeads adds a second check when equality fails. Start with node
  count minus spine length. Subtract the spine length of each ordinary
  head. The residual is the sum over heads of node count minus spine
  length, a sum of nonnegative terms. Zero proves every head numeric,
  including wide values. The scan can finish at zero and never needs
  to enumerate a compressed numeric suffix.
* HybridHeads combines ScanHeads with the local CellHeads fallback.
  This also covers splits outside recognized loops.
* QuickHeads additionally reuses the existing quick survey on selected
  boundary inputs. It tries nonzero heads below 64 and falls back to
  the full tagged head survey when necessary. Both paths yield a
  nested-head flag alongside storage. This replaces a separate shape
  check on that seed. A failed fast path adds work on mixed lists.

The [planner](../arena/Backend/Arena/Planner/JoinPlan.hs) traces physical slot writes and requires
every possibly continuing return to construct a pair whose left field
is the tail of the incoming left field. Only provably zero flags can
be ignored. The boundary trace selects where to prepare extra information.
The loop checks the transfer independently and uses evidence from the
actual seed. A zero result remains valid for every suffix. A nonzero
result only disables the shortcut. The generator guards the loop check
on zero fuel and discards the carried evidence at exit.

## Results

[Generated predictor instructions](FlatStudy.csv) at capacity 65,536
and allowance 32 follow. Reverse uses consecutive integers starting
at one. The unit case holds element size constant.

| Input | RelayBuilt | CellHeads | LoopHeads | ScanHeads | HybridHeads | QuickHeads |
|---|---:|---:|---:|---:|---:|---:|
| Reverse 0 | 526 | 526 | 533 | 535 | 535 | 535 |
| Reverse 8 | 8,060 | 5,523 | 5,538 | 5,540 | 5,540 | 4,488 |
| Reverse 16 | 29,626 | 16,502 | 16,525 | 16,527 | 16,527 | 13,065 |
| Reverse 32 | 146,271 | 66,409 | 66,448 | 66,450 | 66,450 | 54,040 |
| 32 units | 29,981 | 27,561 | 27,600 | 27,602 | 27,602 | 25,131 |
| Nested first | 28,097 | 17,053 | 28,296 | 28,480 | 17,404 | 17,720 |
| Nested last | 32,449 | 32,577 | 32,648 | 32,832 | 32,928 | 33,667 |
| Eight wide heads | 23,930 | 23,994 | 24,033 | 17,885 | 17,885 | 18,054 |
| Sum 12 | 119,036 | 94,832 | 119,036 | 119,036 | 94,832 | 94,832 |

On reverse 32 all five modes removed 31 prefix scans costing 79,302
instructions. QuickHeads also replaced 13,355 entry survey instructions
with 929. Fresh cells fell from 30,470 to 12,334 and collections at
4,096 cells fell from seven to three. [Peak live cells](FlatSpace.csv)
with collection at every allocation rose from 199 to 201. The prepared
tape grew from 6,659 to 6,966 instructions.

In the [local CPU sample](FlatTiming.csv), warm arena execution of the
reverse 32 predictor fell from 1.81 ms to 0.75 ms. Generation through
preparation rose from 56.9 ms to 64.0 ms. At those rates it takes about
seven executions reusing one prepared predictor to recover the extra
setup cost. These timings apply to forecasting. They give no direct
speedup estimate for executing the source program.

## Verification and next investigation

The [driver](FlatStudy.hs) passed 6,931 direct residual checks, including
trees through nine nodes and compressed suffixes, and 19,695 serialized
repeat comparisons across three window configurations. Controls include
continuations that replace a numeric list with a nested one. All 69
shared baseline rows reproduced exactly and all 450 [profile](FlatProfile.csv)
totals matched the corresponding benchmark rows.

Two cuts and two surveys still account for 37,768 of 54,040 instructions
on reverse 32. Next, trace the active fuel at window refreshes and check
whether its storage can be derived from the remaining list. Include
different fuel and list lengths, compressed suffixes and nested heads
to test when the descriptions can safely be shared.
The [fuel reuse study](LinkStudy.md) follows up on these cases.

~~~sh
sh experiments/run-flat-study.sh > /tmp/flat.csv
diff -u experiments/FlatStudy.csv /tmp/flat.csv
sh experiments/run-flat-study.sh profile > /tmp/flat-profile.csv
diff -u experiments/FlatProfile.csv /tmp/flat-profile.csv
sh experiments/run-flat-study.sh space > /tmp/flat-space.csv
diff -u experiments/FlatSpace.csv /tmp/flat-space.csv
sh experiments/run-flat-study.sh timing > /tmp/flat-timing.csv
~~~
