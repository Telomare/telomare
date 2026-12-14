# Predicting the selected arena plan

**The cumulative bound worked as a first check. It was too restrictive
as the only admission rule.** In [13 trials](PredictionStudy.csv) the
predicted fresh cell count matched allocation exactly. All 13 completed
at both comparison capacities. The conservative rule would admit four
at 512 cells and nine at the default 65,536 cells.

The four source steps fit even at 512 cells. The costly cases were
the generated reference and digits predictors run as ordinary programs,
plus a control that discards a temporary every iteration. Model names
here identify the program being executed. The study predicts **arena
execution of that program** independently of any report it returns.

| Program and input | Source step | Reference predictor | Digits predictor |
|---|---:|---:|---:|
| Reverse 64 elements | 262 | 35,523 | 34,212 |
| Sum 32 elements | 297 | 169,002 | 62,796 |
| GCD of adjacent Fibonacci numbers at index 8 | 32 | 51,081 | 6,107 |
| Fibonacci 7 | 397 | 341,545 | 97,668 |

Entries are sufficient session cells under the proposed rule. For
example, the reference Fibonacci predictor allocated 341,544 fresh
cells and started with one. It completed with five dispatch collections
at 65,536 cells and 1,053 at 512 cells. The 100,000-iteration control
required 100,003 cells by the rule and completed with just one dispatch
collection at 65,536. Refining cumulative allocation alone cannot close
these gaps. The relevant quantity is how much survives.

## Method

[ArenaPrediction](ArenaPrediction.hs) follows the Branch graph after
the same Reuse slot assignment used by Machine.prepare. It carries
exact logical values and unbounded natural counters. A simple operation
counts once, a choice adds a test and one move, a repeat adds entry and
one back edge per trip, and halt counts once. A continuing back edge
charges the fuel tail even when it becomes zero. It follows only the
selected arm and stops on the same logical flag or empty fuel as the
machine. It consumes no runtime measurements or instruction budget.

Pair and tail charges distinguish a shared projection from a newly
encoded numeral. Primitive rules cover ordinary prefixes and compressed
suffixes. Addition to an ordinary value can allocate a whole prefix.
Subtraction and division may reuse a suffix, so charging a returned
numeral can overestimate. The width rule covers operand spine lengths
and wide loads, including the implicit tail of a numeral argument.
Multiplication can save a product from two combined banks. Later uses
and host conversion have their own width requirements.

For valid step boundaries the host calculation counts state, input,
annotations and each boundary constructor separately, allowing for
unreachable operands. It counts both edges of shared values. The cell
estimate takes the maximum of seed construction, input counting and
initial occupancy plus all dispatch allocations, result splitting and
next-state counting. Each ordinary node may allocate its own count.
A numeral supplies its own count. Host width also covers the logical
sizes of each tree, all boundary constructors and the unsplit result
root. A [carry regression](SurvivorStudy.md#checks-and-a-correction)
led to the boundary width correction. Output bytes use the
length of the canonical ASCII rendering. Parsing uses separate fixed
limits of 65,536 bytes and 4,096 slots on canonical test inputs.

The CSV work score adds one per instruction, one per fresh cell, a
width charge for numeral construction and tails, and a primitive score.
The latter counts twice the ordinary operand prefixes plus d for linear
operations, d² for multiplication or 32d² for division, where d is the
estimated bank width in 32-bit digits. This is an exploratory score.
It has no validated time interpretation and excludes GC and host work.

## Checks

[PredictionStudy](PredictionStudy.hs) compares the logical result with
Core.Eval or the primitive definition and the actual flat result. It
runs raw dispatch with the unshared input footprint plus the predicted
fresh cells and the predicted bank width, requiring zero collections.
It subtracts loading allocations from the machine counters. A separate
streaming trial requires success at the predicted instruction count and
InstructionLimit one below it. That loader has extra scratch for parsing.

* 18,480 small cases cover selected and expanded definitions. Another
  24 exercise early stops and wide fuel decrements in single and nested loops.
* 12,816 primitive cases cover all six operations, mixed spines and
  widths through 257 bits. Starting at one word per bank, 12,594 width
  estimates matched the first successful width. The maximum excess was
  four words. Fresh allocation matched in 12,748 cases with at most five
  excess cells. No tested bound was too small.
* All 59 records across 26 fixtures ran with individually predicted
  resources after reseeding, then also in persistent sessions using
  per-program maxima. Three additional shared versus parsed state
  histories and 60 wide boundary cases exercise host staging.
* Each table entry and the control ran through the session at the
  estimated capacity and at both comparison capacities. The CSV GC
  counts come from isolated OnFull dispatch, excluding settlement.

Run from the repository root with GHC and the project dependencies.

~~~sh
sh experiments/run-prediction-study.sh > /tmp/prediction.csv
diff -u experiments/PredictionStudy.csv /tmp/prediction.csv
~~~

## Recommendation

Keep this rule as a simple first admission check. The follow-up
[survivor study](SurvivorStudy.md) tests a second check using root maps,
pinned references and partially built results. It measures the additional
prediction work and validates the [collection work rule](PauseStudy.md)
on the same workloads.

This Haskell experiment expands shared trees during accounting and
executes the logical path during prediction. It does not establish
universal bounds, predictor efficiency, physical time or space constants,
or a portable report. The [conformance review](ArenaConformance.md)
still applies. No production backend or CLI behavior changed.
