# Generating root sums from scheduled slots

**Use a static scan inside the refresh branch.** On all 13 benchmark
plans a skipped update took 35 arena instructions and allocated 10
cells, exactly matching the same update with an empty root map. An
instruction with zero allocation took nine instructions and allocated
nothing. These figures use the controlled inputs below. The number of
mapped roots ranged from four to 229.

The [previous core rule](SumWindowStudy.md) accepted a list of sizes
already selected by the host. The [new generator](SiteWindowRule.hs)
takes that selection into core. Its input contains the entire vector
of cached slot sizes, including stale entries, plus temporary sizes.
The Haskell plan interpreter still supplies the cached sizes, allocation
charges and control flow. The generated term handles selection, summation,
credit, cumulative attempts, peak and check count.

## What changed

The generator reads the Reuse schedule and [root maps](../arena/Backend/Arena/Roots.hs).
For a normal allocating instruction the extra vector contains the active
fuels. At a continuing back edge it also includes the current loop's
fuel and next state. Pinned state and its annotation retain their separate
charge. Terms are shared within a plan by the set of frame indices and
the number of extra entries. The reference Fibonacci predictor has
25,352 static sites and 6,188 distinct keys. The lookup table prepares
terms lazily as keys are visited.

Five translations use the same [accounting update](SumWindowRule.hs).

* **Eager** constructs the selected list before calling the old rule.
* **Guarded** binds and folds that list only on refresh.
* **Direct** adds the selected projections without making a list.
* **Cursor** binds intermediate tails and partial sums, avoiding repeated
  traversal of the prefix.
* **Scan** threads a pair of the remaining vector and total through a
  static sequence. Each step skips the gap to the next mapped slot,
  adds its head and advances past it. Gaps contribute no sizes. No
  runtime mask, loop over the frame or selected list is required.

The guard comes before the scan. A zero allocation returns the old
state. An allocation covered by credit updates the counters without
projecting a frame element. A refresh scans temporary sizes and then
mapped slots. Tail projections work even when trailing zero entries
compress into a numeral.

## Results

The [site measurements](SiteWindowStudy.csv) take the widest static
map in each plan, including potentially cold paths. The largest map
belongs to the reference GCD predictor, with 222 frame slots and seven
temporary entries. The refresh results for that map are below. DAG
counts refer to distinct core subterms. Tape counts include both
alternatives. Dispatch counts only instructions actually taken.

| Style | Core DAG | Tape | Dispatch | Fresh cells | Collections in 512 cells |
|---|---:|---:|---:|---:|---:|
| Eager | 1,911 | 777 | 3,491 | 934 | 3 |
| Guarded | 1,915 | 775 | 3,487 | 930 | 16 |
| Direct | 2,119 | 986 | 962 | 241 | 0 |
| Cursor | 1,494 | 986 | 962 | 241 | 0 |
| Scan | 324 | 986 | 962 | 241 | 0 |

The smaller Scan DAG still produced a longer tape than Eager. The arena
eliminates repeated projection work in Direct, so Direct, Cursor and
Scan tied on dispatch here. The interpreter benefited from the explicit
scan. The [local timings](SiteWindowTiming.csv) for this refresh were
58.6 µs for Direct, 17.5 µs for Cursor and 7.37 µs for Scan. On the
arena all three took about 20 µs. A skipped update went from 732
instructions with Eager to 35 with Scan.

The timing driver measures prepared terms on controlled size vectors.
It reports median CPU time and cumulative allocation per call over five
warmed batches. The arena measurement includes creating a 512-cell
machine with four words per bank and loading and unloading the value.
The interpreter already has a core value. Compare variants within each
engine. The digits work column is an interpreter model measurement.
It is not elapsed time or an arena time guarantee.

## Whole paths and the remaining cost

The [path replay](SiteWindowPaths.csv) matched native SumWindow on
the step result and all accounting fields for every workload at 65,536
cells with 32 cells of credit. The host ran the selected logical path
and invoked the generated Scan update at each applicable operation.
For example, the reference Fibonacci predictor had 341,544 bounded
attempts, 10,350 root checks and a peak estimate of 3,349 cells.

The [adapter experiment](SiteWindowAdapter.csv) also tried letting the
host omit both vectors when credit sufficed, including zero allocation.
It still invoked the same generated update. Across the 13 workloads
this reduced the sum of single-pass CPU measurements from 13.73 s to
9.25 s and cumulative GHC allocation from 210 GB to 142 GB. The passes
include the logical forecast, generating visited terms and constructing
inputs. They ran in a fixed order, so treat these numbers as indicative.
Cumulative allocation is churn over the whole run, not peak memory.

The [straight-line block study](BlockStudy.md) now keeps the frame inside
the generated computation. It compares constructing the size vector at
each update with reading the live bindings directly on refresh. Control
flow, physical accounting and admission checks remain open.
Production execution and CLI behavior are unchanged.

## Verification

The [driver](SiteWindowStudy.hs) compared all five translations with
native SumWindow on 5,361 stress cases and four compiled steps at
(16 cells, zero credit allowance) and (65,536 cells, allowance 32).
These are predictor inputs, not promises that the step fits in 16 cells.
It checked 120 small serialized cases on the reference interpreter
without intrinsics and on the arena. Sparse maps, compressed zero tails
and stale slots are covered. With a one-word arithmetic bank, a selected
four-limb value caused scratch refusal on refresh. A skipped update
or a wide value in an unmapped slot succeeded.

The 195 benchmark rows check results and allocation, require success
at the predicted tape limit and refusal one instruction below, and
compare guarded skip costs with an empty map on the same full input.
The previous sum-window table also reproduced without changes.

~~~sh
sh experiments/run-site-window-study.sh > /tmp/sites.csv
diff -u experiments/SiteWindowStudy.csv /tmp/sites.csv
sh experiments/run-site-window-study.sh paths > /tmp/paths.csv
diff -u experiments/SiteWindowPaths.csv /tmp/paths.csv
sh experiments/run-site-window-study.sh timing > /tmp/timing.csv
sh experiments/run-site-window-study.sh adapter > /tmp/adapter.csv
~~~
