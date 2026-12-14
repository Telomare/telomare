# Computing just the right child's metadata

**Use ShortSide as the experimental baseline.** It fixed the two-list
regression from the [branch demand study](DemandStudy.md) and reduced
predictor dispatch on the larger sum and Fibonacci examples by 24.8%
and 22.2%. Reverse did not use this optimization. The production
engines and admission rules are unchanged.
Across 48 workloads ShortSide improved dispatch on 12 and tied
GuardTail on 36. Peak cells decreased on eight and tied on 40.

## What changed

When only the tail's metadata is needed, its ordinary prefix is already
known. Drop one link from the parent's prefix, saturating at zero.
If the result is zero, the tail is numeric. Its length gives its node
count and the existing limb helper gives its storage. This covers zero,
a compressed parent and an ordinary link exposing a wide numeral.

Otherwise the parent must be an ordinary pair. For both logical nodes
and unshared arena cells, the parent total equals one plus the two
child totals. The [generator](BlockPrediction.hs) can therefore measure
either child. It takes the right result directly or subtracts the left
result and one from the parent. The storage identity concerns the
unshared forecast. It does not count distinct heap addresses.

The new helper tracks a single child's nodes and storage. It starts
with the two spine lengths and a gap equal to the nodes still
undiscovered in either tree. Each newly exposed nonzero head reduces
that gap by its spine length. Work on the other tree still matters
because a gap of zero proves every remaining spine numeric. The two
work lists alternate rounds so a huge numeric suffix cannot monopolize
the search while the other side contains undiscovered heads.

Only selected spines contribute nodes and cells. Their tags encode
one plus the number of deferred zero heads. A later nonzero head
makes that run ordinary, while a numeric suffix absorbs the zeros
before limb counting. A zero tag identifies an unselected spine.
The combined node count bounds the loop since each visit consumes
at least one logical node.

* RightOnly counts the right child. LeftDelta counts the left child
  and subtracts. Both retain the original traversal's work-list
  termination rule, with an immediate return for an empty selection.
* EarlyRight and EarlyLeft track unfinished selected spines. A split
  into two nonempty spines adds one, finishing a spine removes one,
  and work on the other side leaves the count unchanged. Once it
  reaches zero, further work cannot change either selected total.
* ShortSide uses the early stop and selects the shorter right spine
  of the two children. Ties go to the right child. This is a cost
  heuristic. A short spine can contain large nested heads.

## Results

Each entry is a [predictor instruction count](RightStudy.csv), including
the predictor's boundary work. The capacity is 65,536 and the allowance
is 32. The larger list examples use consecutive numbers starting at one.

| Input | GuardTail | RightOnly | LeftDelta | EarlyRight | EarlyLeft | ShortSide |
|---|---:|---:|---:|---:|---:|---:|
| Two lists | 12,230 | 10,172 | 10,180 | 10,568 | 10,576 | 10,580 |
| Small head | 6,482 | 5,599 | 5,302 | 5,865 | 3,155 | 3,168 |
| Small tail | 6,605 | 5,350 | 5,661 | 3,361 | 5,931 | 3,373 |
| Wide head | 11,592 | 8,993 | 10,115 | 9,248 | 10,275 | 9,260 |
| Nested head | 11,048 | 9,296 | 9,204 | 9,679 | 8,164 | 8,177 |
| Nested tail | 11,032 | 9,164 | 9,272 | 8,124 | 9,655 | 8,136 |
| Reverse 16 | 162,861 | 162,861 | 162,861 | 162,861 | 162,861 | 162,861 |
| Sum 12 | 315,076 | 295,084 | 269,303 | 298,716 | 234,227 | 237,071 |
| Fibonacci 7 | 397,835 | 373,819 | 337,100 | 380,198 | 308,442 | 309,342 |

EarlyLeft wins on these compiled examples but does extra work on the
small-tail probe. ShortSide handled both orientations well. On two
equal lists, early stopping saves only one visit and the extra counter
costs more than it saves. ShortSide still beat the earlier PairSurvey
result of 11,928 instructions. [Peak live cells](RightSpace.csv)
fell from GuardTail's 128 to 119 there, two above PairSurvey's 117.

The [profile](RightProfile.csv) explains the larger gains. In sum 12
the direct right scan took 1,358 visits across 26 calls. ShortSide
took 66 visits across 13 calls. Empty selections avoid the helper loop.
On Fibonacci 7 the corresponding totals fell from 1,385 visits to 43.
Peak cells stayed at 233 for sum 12, 209 for Fibonacci 7 and 191 for
reverse 16. The [local timing sample](RightTiming.csv) shows warmed
flat arena execution falling from 4.25 to 3.24 ms on sum 12 and
6.15 to 4.86 ms on Fibonacci 7. Setup still dominates a single
invocation. Generation and preparation took about 372 ms for Fibonacci 7.

## Next experiment

Reverse 16 still spends 146,012 of 162,861 instructions in joint
surveys. Investigate counting the left child and tracking its ordinary
prefix in the same pass when both children need descriptions. Parent
totals can supply the right nodes and storage, and the parent prefix
supplies the right prefix. Keep the numeric shortcut and measure how
often the added demand for parent storage forces a new traversal.

## Reproduction

The [driver](RightStudy.hs) checks each helper on 7,508 cases, including
every tree through nine nodes, wide values around limb boundaries,
nested children and long zero runs. It compares serialized core and
flat arena answers with logical node counts and the independent
storage model. The five new modes also run 14,205 serialized repeat
comparisons. Benchmarks check predicted answers, accounting and tight
instruction limits. All 308 profiled totals matched the benchmark
counts and all 82 overlapping baseline rows reproduced exactly.
The timing file varies by run.

~~~sh
sh experiments/run-right-study.sh > /tmp/right-study.csv
diff -u experiments/RightStudy.csv /tmp/right-study.csv
sh experiments/run-right-study.sh profile > /tmp/right-profile.csv
diff -u experiments/RightProfile.csv /tmp/right-profile.csv
sh experiments/run-right-study.sh space > /tmp/right-space.csv
diff -u experiments/RightSpace.csv /tmp/right-space.csv
sh experiments/run-right-study.sh timing > /tmp/right-timing.csv
~~~

The [left prefix study](PrefixStudy.md) tests this extension for both children.
