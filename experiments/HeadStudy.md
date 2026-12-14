# Sizing nested heads during the first traversal

**Use Planned for the next straight-line predictor experiments.**
It sizes the first few heads once and reuses those sizes as the program
drops links. Retaining four nested suffixes now takes 7,937 predictor
instructions, down from 50,018 with [Selective](TailStudy.md) and
37,268 with Guarded. The cost is eight extra occupied arena cells at
the measured peak compared with Selective.

## Results

[Dispatch counts](HeadStudy.csv) measure the predictor. The last two
columns are warmed [arena CPU times](HeadTiming.csv) in microseconds.
The three fixed capacities use the full tree traversal. Planned chooses
a capacity per boundary value and tries a shortcut for small heads.

| Case | Selective | 2 heads | 4 heads | 8 heads | Planned | Selective µs | Planned µs |
|---|---:|---:|---:|---:|---:|---:|---:|
| Keep 2 nested tails | 29,802 | 7,655 | 7,747 | 8,003 | 7,682 | 372.6 | 100.0 |
| Keep 4 nested tails | 50,018 | 27,872 | 7,910 | 8,166 | 7,937 | 629.5 | 102.9 |
| Keep 8 nested tails | 84,608 | 62,461 | 42,497 | 8,497 | 8,524 | 1,060.1 | 112.7 |
| Keep 10 nested tails | 98,992 | 76,846 | 56,884 | 22,888 | 22,915 | 1,229.8 | 295.7 |
| Only fourth nested tail | 17,553 | 17,413 | 7,748 | 8,004 | 7,775 | 210.5 | 99.4 |
| Keep 4 dense tails | 4,453 | 4,882 | 4,924 | 5,064 | 1,510 | 60.9 | 26.7 |
| Late nested head | 13,951 | 8,212 | 2,733 | 2,797 | 3,108 | 178.0 | 45.6 |
| Wide heads | 21,197 | 18,270 | 15,450 | 15,658 | 15,483 | 1,243.3 | 878.9 |

The nested cases use sixteen copies of (1, 7). The dense cases use
32 ones. Planned reduced dispatch on 17 of 18 inputs and tied on a
standalone 2¹²⁸ numeral. That numeral still took 8,982 instructions
and its measured time rose slightly. Fixed caches slowed dense lists.
The shortcut accounts for the improvement there. It adds work when a
late nested head forces a restart.

For four retained nested tails the static tape fell from 3,438 to 2,239
instructions, actual fresh allocation from 11,228 to 1,861 cells and
collections from two to zero in a 4,096-cell arena. The
[peak occupancy runs](HeadSpace.csv) collect before every dispatch
allocation and include the loaded input. On that case, Selective peaked
at 80 cells, the two-head version at 86, Planned at 88 and the eight-head
version at 96. For eight retained tails Planned also peaked at 96.
For four retained dense tails it reduced the peak from 55 to 47.
A bound on how many totals are retained does not bound all traversal
storage. Pending work, the widths of totals and temporary vector updates
also contribute.

## How it works

The [generator](BlockPrediction.hs) traces consecutive tail projections
on the original graph before slot reuse. For each boundary value with
at least two such projections, Planned takes the longest identified
chain and caps it at eight. Eight is the largest capacity tested here.
It is a tuning choice. The count of projections can exceed the number
of suffix sizes actually consumed.

Each pending spine in the [fair traversal](SurveyStudy.md) carries the
index of the original head it belongs to, or a marker for the root or
an untracked head. Descendants inherit the index. When a root head is
discovered, the index includes any preceding zero run. Ordinary pairs
and terminal numeral limbs contribute to the overall total and to the
owning head's total. The vector stores only storage counts. Node counts
for later operations still come from the exact cut calculation.

For an ordinary suffix, dropping the first link subtracts one cell and
the stored head size. A numeric result takes its own limb count, even
when the last ordinary link exposes a compressed suffix. Beyond the
cache, the predictor resumes Selective's calculation. Intermediate
instruction charges and live-root checks remain in place.

The shortcut starts with the exact node count minus the root spine
length. It subtracts each examined head's spine length and stops on
zero difference. Since these spines are disjoint, zero certifies that
no examined head contains another nonzero head and that the rest of the
root is numeric. The shortcut only accepts nonzero head lengths below
64, so all accepted heads use zero limb cells. This conservative cutoff
is smaller than the arena's immediate range. A zero head, an obviously
nested head or a longer head ends the attempt. An outstanding difference
triggers the full traversal from the original boundary. In particular,
the shortcut never walks a huge compressed run of zero heads.

## Checks and next step

The [driver](HeadStudy.hs) checks 12,498 serialized surveys against
independent totals, nested flags and individual head sizes. It includes
all trees through eight nodes, sparse positions across the cache boundary,
late nesting and 2¹²⁸ suffixes. It also runs 2,060 previous survey checks,
7,232 tail comparisons and 7,688 general block comparisons. The 90
benchmark rows check predictions on the interpreter and arena, including
allocation bounds, arithmetic width, exact instruction limits and one
instruction below. Forced collection runs check the same answers.
Timing follows the [block protocol](BlockStudy.md) with five warmed
batches in fixed order. These are experimental dispatch predictions on
valid boundaries. Production execution and the CLI are unchanged.

The [conditional predictor study](BranchStudy.md) now compares shared
surveys with moving work into one arm. It also tests which parts of the
selected description need to survive a join. The larger cache trade-off
beyond eight retained heads remains open.

~~~sh
sh experiments/run-head-study.sh > /tmp/heads.csv
diff -u experiments/HeadStudy.csv /tmp/heads.csv
sh experiments/run-head-study.sh space > /tmp/heads-space.csv
diff -u experiments/HeadSpace.csv /tmp/heads-space.csv
sh experiments/run-head-study.sh timing > /tmp/heads-timing.csv
~~~
