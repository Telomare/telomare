# Where compiled predictors spend their instructions

**Try sharing a one-link suffix count within an iteration next.**
In the three compiled programs with expensive traversals, every exact
repeat of a traversal within an iteration was a call to `suffixNodes`
with distance one. The [generator](BlockPrediction.hs) uses this count
for both projections. The right child needs the count directly and the
left child can subtract it from the parent's node count less one.

## Measured dispatch

These are BuiltState predictor instructions at capacity 65,536 and
allowance 32. Cut counts nodes left after dropping links from the front
of a spine. Survey computes prefix and storage.
The last column is the subset of Cut instructions spent repeating an
identical call in the same iteration. It overlaps the Cut column.

| Input | Total | Cut | Survey | Repeated Cut in iteration |
|---|---:|---:|---:|---:|
| Reverse 8 | 46,612 | 23,455 | 18,228 | 11,008 |
| Reverse 16 | 289,960 | 172,618 | 107,909 | 82,000 |
| Sum 6 | 97,444 | 47,285 | 38,012 | 18,918 |
| Sum 12 | 516,136 | 284,007 | 207,940 | 115,924 |
| Fibonacci 5 | 145,999 | 61,948 | 51,371 | 25,479 |
| Fibonacci 7 | 582,024 | 272,222 | 221,398 | 112,537 |
| GCD (34, 21) | 4,695 | 0 | 0 | 0 |
| Push 24 | 9,240 | 0 | 2,581 | 0 |
| Swap 24 | 8,085 | 0 | 2,581 | 0 |

Reverse and sum use lists of consecutive numbers starting at one.
Increasing the length also increases the elements. Two sizes cannot
establish asymptotic behavior. The [raw profiles](ProfileStudy.csv)
include both WindowFuel and BuiltState. Their Cut and Survey costs agree
on all compiled examples. On push 24, WindowFuel spent 149,431 instructions
in those two traversals. BuiltState left just the 2,581 at entry.

| BuiltState | Entry | Loop bodies | Exit | Cut + Survey inside bodies |
|---|---:|---:|---:|---:|
| Reverse 8 | 1,609 | 44,929 | 74 | 40,382 |
| Sum 6 | 1,469 | 95,899 | 76 | 84,458 |
| Fibonacci 5 | 327 | 144,975 | 697 | 113,319 |
| GCD | 363 | 4,258 | 74 | 0 |

For reverse 8, sites 2413 and 4323 each execute seven cuts costing 7,287
instructions per site in total. All seven calls at 4323 repeat an earlier
call within the iteration. Site 3982 accounts for the remaining 3,721
repeated instructions. All are under generated guards. For sum 6 and
Fibonacci 5 the largest such repeat sites are 17821 and 27227.

The repeated work represents 17–24% of total dispatch on the original
three inputs. Equal values can come from different expressions. A compiler
would need to prove that both projections use the same parent, keep the
count available and avoid evaluating a traversal on a previously cheap
branch. Start with one shared `remaining parent oneE` binding where both
uses are dominated by the same guard. Measure any increase in live cells,
tape size and work on single-projection paths. Repeated storage surveys
across iterations are a separate opportunity.

## Method and checks

The [profiler](ProfileStudy.hs) matches compiled helper loop bodies to
their defining code, visits conditionals in lowering order and pairs
loops with SSA parameter IDs. It rejects a change in loop count after
pruning or a mismatch between unclassified loops and source repeats.
IDs are specific to a generated graph. It replays the unchanged graph
on logical values. Only the chosen branch executes.

* A helper owns Enter, its body, Back and any nested width tests.
  Iterations count executions of its own body. Other includes setup,
  unpacking, guards, bookkeeping, source loop control and Halt. Width
  covers standalone limb-count loops. Dispatch counts weight each
  instruction equally and exclude profiling overhead.
* Phase follows the enclosing source repeat. Entry precedes the first
  repeat in the outer block. Exit includes intervening outer work between
  repeats and Halt. Branch depth counts enclosing generated choices,
  including accounting guards. Branch rows are already in phase totals.
* For Cut and Survey, the profiler checks node and spine counts against
  the logical tree. It tracks exact helper arguments across the run
  and separately within each iteration, clearing local history on
  iteration entry and loop exit. The seen-tree column also counts
  different operations on an equal tree. These columns overlap. The
  profiler checks that local repeated cuts in this sample drop one link.
* All 18 runs check answers against the independent models and flat arena,
  and reconcile total dispatch with the predicted instruction limit and
  refusal one instruction below. All 12 overlapping totals match the
  [loop state study](StateStudy.csv).

~~~sh
sh experiments/run-profile-study.sh > /tmp/profile.csv
diff -u experiments/ProfileStudy.csv /tmp/profile.csv
~~~

The [suffix count study](CutStudy.md) tests sharing one-link counts within an iteration.
