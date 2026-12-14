# Spacing root sums in the arena predictor

**Use spaced root sums for the first portable prototype.** With a
32-cell allowance, the cumulative check plus root sums admitted all
13 benchmark programs at the default 65,536 cells. The term needs no
mutable identity marks. Keep occasional tracing available in the Haskell
experiment for tighter arenas or more demanding collection budgets.

## When does counting shared references matter?

The [driver](SumWindowStudy.hs) uses the same four steps, eight
generated predictors and temporary-pair control as the
[tracing experiment](WindowStudy.md). Each completed at every tested
capacity. The table counts sufficient cell checks. Both second checks
can fall back on the cumulative certificate and use the same allowance
of 32 cells.

| Capacity | Cumulative alone | With root sums | With tracing |
|---:|---:|---:|---:|
| 512 | 4 | 5 | 13 |
| 1,024 | 4 | 6 | 13 |
| 2,048 | 4 | 7 | 13 |
| 4,096 | 4 | 9 | 13 |
| 8,192 | 5 | 13 | 13 |
| 16,384 | 5 | 13 | 13 |
| 65,536 | 9 | 13 | 13 |

8,192 was the first **sampled** capacity where root sums admitted
everything. There is no universal threshold. At 4,096 cells the two
reverse predictors and both sum predictors still failed this check.
Each list can be reachable from several slots. The sum pays for each
reference and spacing alone cannot remove that duplication.

The [results](SumWindowStudy.csv) also show why a space check alone
is insufficient. For the eight workloads needing a second check at
8,192 cells, root sums allowed 192 dispatch collections and tracing
allowed 109. Their structural work bounds were 3,794,724 and 1,013,222
respectively, with 957,706 units observed. At default capacity both
methods allowed nine collections across the four relevant workloads.
The root-sum work bound was 682,038 units, 13.7% above tracing's
599,703. The probe counted 595,473. A looser survivor estimate charges
more marking per pass even when the pass bounds agree.

## Accounting rule

[SumWindow](SurvivorPrediction.hs) follows the same logical branches,
repeats, active fuels and physical slot maps as the previous study.
It caches each value's unshared physical size. No labels or visit marks
are allocated for this policy. For capacity C, maximum allowance W and
an instruction with allocation bound a, maintain five natural numbers.

* Current bounds survivors just before the last possible allocation
  of the instruction, including partial results.
* Credit limits how many additional cell attempts can be covered
  without reading another root map.
* Peak takes the maximum current bound over the path.
* Cumulative attempts and the number of root checks are diagnostic
  counters. Attempts also enter the collection-work formula.

Start all five at zero. A zero charge leaves them unchanged. Otherwise
add a to cumulative attempts. If a fits the credit, add a to current
and subtract it from credit. Otherwise count one check and set

~~~
current = pinned + sum(root sizes) + a - 1
credit  = min(W, max(0, C - 1 - current))
~~~

Update peak on both paths. The roots include active fuel, mapped slots
and the protected next state on a continuing back edge. Pinned state
and its exact annotation are charged once separately. Repeated
references may be charged again. A skipped site adds at most the last
allocation of the previous site plus a − 1 partial cells of its own.
This assumes no intervening operation resurrects a dead reference.

A refreshed count uses the full sum at that site. A skipped run can
increase it by at most W without crossing C − 1. Thus the peak can be
at most the all-site sum peak plus W, and a successful full-sum cell
check remains sufficient. Skipping a large overestimate can also
improve the bound. Recompute for each capacity. Host staging, arithmetic
width, instruction and output requirements still apply independently.

## Portable core experiment

[SumWindowRule](SumWindowRule.hs) builds a closed core term for the
update above. Its input is (capacity, allowance, pinned cells,
allocation bound, list of root sizes, state). The state is the five
fields above in order. The output is the updated state. The refresh
branch uses the root list itself as repeat fuel. A suffix of zero sizes
can compress into a numeral while preserving its right-spine length.

The Haskell plan interpreter still supplies the logical path, allocation
charges and root sizes. The test adapter passes the list on every call
to make the core term decide when to sum it. In generated code the
root-size expressions should live inside the refresh branch so skipped
checks can avoid building a list. The timing study measures Haskell
policies only. The full cost program still needs a
boundary-to-report translation.

The tests compare final accounting state and program result between
the core update and Haskell across 5,361 stress cases and the four
source steps at allowances 0, 8 and 32. They cover mixed arithmetic,
wide fuel, staging and pinned state. The serialized term also runs
through the arena and reference evaluator on 144 small inputs, plus
an intrinsic-enabled check against the arena at 2^128. Twelve growing
results test both sides of the real allocation limit. Forced collection
checks peak survivors. OnFull probes check pass counts and work.

## Prediction overhead and next step

The [timing table](SumWindowTiming.csv) gives warmed median CPU
nanoseconds and cumulative GHC allocation per call on prepared graphs.
Here are sums of the medians for the four workloads needing a second
pass at 65,536 cells. Work units refer to dispatch collection only.

| Haskell policy | CPU | Allocated bytes | Collection work bound |
|---|---:|---:|---:|
| Sum every site | 476 ms | 7.37 GB | 682,674 |
| Trace with allowance 32 | 133 ms | 923 MB | 599,703 |
| Sum with allowance 16 | 110 ms | 1.02 GB | 681,477 |
| Sum with allowance 32 | 98 ms | 829 MB | 682,038 |
| Sum with allowance 128 | 88 ms | 677 MB | 678,384 |

The 32-cell rule reduced root checks from 708,179 to 21,462.
Allowing 128 cells saved another 10 ms here. Its slightly lower work
bound depends on which sites were checked. There is no monotone
improvement guarantee. Keep 32 as a starting point for portable
experiments and compare 128 on larger inputs.

At 512 cells, across the nine workloads needing a second check,
allowance 16 took 525 ms with sums and 228 ms with tracing. Large
sums frequently leave no credit. This experiment completes the whole
forecast even when the space check would already decline. These
figures exclude the cumulative pass, compilation and execution.
They provide neither a bound on predictor resources nor a portable
runtime comparison.

The [scheduled root-sum study](SiteWindowStudy.md) generates slot
selection and summation directly from allocation sites and checks
that skipped updates cost the same as an empty map. No execution
defaults, public models or CLI options changed.

## Reproduction

~~~sh
sh experiments/run-sum-window-study.sh > /tmp/sums.csv
diff -u experiments/SumWindowStudy.csv /tmp/sums.csv
sh experiments/run-sum-window-study.sh timing > /tmp/sum-timing.csv
sh experiments/run-sum-window-study.sh core > /tmp/window.core
sh experiments/run-window-study.sh > /tmp/window.csv
diff -u experiments/WindowStudy.csv /tmp/window.csv
~~~
