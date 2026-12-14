# Joint surveys inside compiled loops

**Use PairSurvey as the next experimental baseline.** It reduced
predictor dispatch on seven of 36 workloads and tied [StrictCut](CutStudy.md)
on the remaining 29. It increased peak live cells on sum and Fibonacci.
BranchSurvey delivered larger gains in the compiled loops, but one
branch probe more than doubled its dispatch. Keep that variant for
investigating when a projection actually needs metadata.

## Results

The [benchmarks](JointStudy.csv) count instructions executed by the
generated predictor with capacity 65,536 and allowance 32. The two list
programs use consecutive integers starting at one. Results include
boundary preparation inside the predictor.

| Input | StrictCut | PairSurvey | EagerSurvey | TailSurvey | BranchSurvey | RightFirst |
|---|---:|---:|---:|---:|---:|---:|
| Reverse 8 | 35,287 | 33,820 | 29,879 | 41,552 | 29,879 | 33,820 |
| Reverse 16 | 207,299 | 194,024 | 162,861 | 248,082 | 162,861 | 194,024 |
| Sum 6 | 77,761 | 71,936 | 64,737 | 73,098 | 64,641 | 71,005 |
| Sum 12 | 398,679 | 357,778 | 307,410 | 362,712 | 307,216 | 350,109 |
| Fibonacci 5 | 119,003 | 112,854 | 103,454 | 118,056 | 103,458 | 111,147 |
| Fibonacci 7 | 465,188 | 438,035 | 388,748 | 454,887 | 388,756 | 428,749 |
| GCD (34, 21) | 4,623 | 4,623 | 4,619 | 4,568 | 4,619 | 4,619 |
| Test head | 3,069 | 3,069 | 6,626 | 3,055 | 6,626 | 3,069 |
| Test tail | 5,229 | 5,229 | 6,621 | 5,220 | 6,621 | 6,621 |

PairSurvey saved 6.4%, 10.3% and 5.8% on the larger reverse, sum and
Fibonacci cases. Their [warm arena CPU times](JointTiming.csv) went
from 2.68 to 2.50 ms, 5.30 to 4.66 ms and 6.85 to 6.56 ms respectively.
These local samples exclude generation and preparation. On sum 12 the
serialized predictor grew from 72,292 to 76,556 bytes while the prepared
tape shrank from 20,248 to 19,562 instructions.

| Input | Fresh cells, StrictCut → PairSurvey | Peak cells, StrictCut → PairSurvey | Peak cells, BranchSurvey |
|---|---:|---:|---:|
| Reverse 16 | 46,443 → 43,104 | 169 → 169 | 191 |
| Sum 12 | 91,859 → 81,602 | 215 → 233 | 233 |
| Fibonacci 7 | 115,458 → 108,510 | 197 → 209 | 209 |

[Peak cells](JointSpace.csv) measure high water with collection at every
allocation. Reduced total allocation can coexist with more live
intermediate values. Programs near their space limit warrant separate
checks.

## Policies

The [generator](BlockPrediction.hs) reuses the [joint boundary
survey](ChildStudy.md) for uncached parents without a specialized tail
path. It retains the original parent and adds descriptions of the two
children. One traversal collects their prefix and storage fields and the
left node count. The right count follows from the parent count. If the
two spine lengths account for all child nodes, both children are numeric
and the traversal is unnecessary. Slot reads on an overwriting instruction
see the old binding. A later use of the same physical slot starts fresh.

* PairSurvey requires direct reads of both sides in the same block,
  counting primitive operands as uses of both. It ignores reads inside
  nested arms when making this decision.
* EagerSurvey requests both descriptions even for a single projection.
* TailSurvey extends PairSurvey for a lone right projection. A parent
  prefix of at most one certifies a numeric tail. Otherwise it runs
  the joint survey and retains only the right description. Discarding
  the left can cost another traversal when a later branch uses it.
* BranchSurvey also considers reads inside either arm of a subsequent
  choice. RightFirst allows this lookahead only for a right projection.
* All variants retain StrictCut for eligible remaining suffix counts.
  Dead bindings may disappear, and the existing branch placement pass
  can sink work into a selected arm.

## Where the extra work comes from

In testHead the state is a 24-element list paired with 3. The loop tests
the head for zero, returns the tail on the selected path and stops. The
test needs only the head value. The tail is numeric and StrictCut can
describe it without walking the list. BranchSurvey sees both projections
and runs a 3,526-instruction joint traversal inside the selected arm.
The [site profile](JointProfile.csv) shows dispatch rising from 3,069
to 6,626. Looking across choices can therefore be expensive even when
the traversal runs only on the chosen path.

With a 24-element head and a numeric tail of 2¹²⁸, a lone right projection
cost 6,772 instructions with StrictCut, 11,528 with EagerSurvey and
6,756 with TailSurvey. All six policies agreed on the zero-trip guard
probe at 1,987 instructions. The swap probes use a directly constructed
pair, so the existing loop-state policy can supply both descriptions
before the new pass sees the projections.

For the **next experiment**, decide whether to combine traversals after dead
fields have been removed. Track which projections need only a value,
which need a node count and which actually request storage in each arm.
Try to recover BranchSurvey's gains while retaining the numeric shortcut
on testHead and the separate single-child paths.

## Reproduction

The [driver](JointStudy.hs) ran 14,025 serialized comparisons across
five new modes and three window configurations, including nested loops,
wide values and early exits. The 216 benchmark rows check the independent
models, interpreter and flat arena, including tight instruction limits.
All 192 profiled totals agreed with the benchmark dispatch counts.
The earlier StrictCut study reproduced exactly. Production behavior is
unchanged.

~~~sh
sh experiments/run-joint-study.sh > /tmp/joint.csv
diff -u experiments/JointStudy.csv /tmp/joint.csv
sh experiments/run-joint-study.sh profile > /tmp/joint-profile.csv
diff -u experiments/JointProfile.csv /tmp/joint-profile.csv
sh experiments/run-joint-study.sh space > /tmp/joint-space.csv
diff -u experiments/JointSpace.csv /tmp/joint-space.csv
sh experiments/run-joint-study.sh timing > /tmp/joint-timing.csv
~~~

The [branch demand study](DemandStudy.md) tests these decisions after dead fields are removed.
