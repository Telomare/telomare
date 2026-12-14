# Predicting straight-line arena blocks in core

**Keep the frame inside core and investigate mixed trees next.** On the
widest fan test, direct access to live sizes cut interpreter time from
573 to 215 µs. The arena ran either version in about 39 µs. But changing
one immediate numeral inside a pair from 16 to 1,024 raised the compact
predictor's dispatch count from 881 to 31,641. The original step still
took five instructions. That cost matters before we put a predictor
inside a loop.

## What the term computes

The [generator](BlockPrediction.hs) specializes the Reuse schedule and
entry root maps for a fixed capacity and credit allowance. Its only input
is the ordinary boundary ((state size, input size), (state, input)) with
exact logical node counts. A slot carries the value, spine length, ordinary
prefix length, unshared storage and a bound on nodes for traversal fuel.
Constructed pairs keep references to their children during generation.
Projections can reuse those descriptions. A destination is replaced only
after reading its entry roots, even when it aliases an operand.

The result contains the step value, dispatch count including halt,
structural work score, arithmetic bank width and five SumWindow fields
(current bound, credit, peak live bound, cumulative allocation attempts
and refresh count). Each update includes pinned state and its annotation
when recomputing the bound. The score has no calibrated time conversion.
These are dispatch predictions for the original step. The CSV measures
the cost of running the **predictor itself**.

* **Frame** rebuilds a vector of all slot sizes and calls the
  [previous static scan](SiteWindowStudy.md) at each accounting site.
* **Fused** uses the same [window rule](SumWindowRule.hs) with direct
  references to the mapped sizes inside the refresh branch.
* **Compact** applies Core.Build.optE to Fused before lowering to core,
  dropping unused bindings and inlining single uses.

All three handle projections, constants, pairing and all six recognized
arithmetic intrinsics. The generator rejects choices and repeats left
after intrinsic recognition. Helper loops in the generated core term
execute normally. This experiment leaves production execution, the CLI
and admission policy unchanged.

## Measurements

Selected rows from the [counts](BlockStudy.csv) and [timings](BlockTiming.csv).
Tape lengths are static. Dispatch and allocated cells exclude loading the
input. Times are microseconds per invocation.

| Step | Mode | Step tape | Predictor tape | Dispatch | Cells | Interpreter | Arena | Host adapter |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| sum | Compact | 5 | 1,079 | 275 | 91 | 8.8 | 10.4 | 1.4 |
| chain24 | Compact | 29 | 4,008 | 1,435 | 396 | 56.7 | 26.3 | 14.2 |
| fan16 | Frame | 52 | 7,738 | 2,317 | 646 | 573.1 | 39.6 | 46.3 |
| fan16 | Fused | 52 | 7,739 | 2,318 | 646 | 215.0 | 39.4 | 46.3 |
| fan16 | Compact | 52 | 7,739 | 2,317 | 645 | 203.8 | 39.4 | 46.3 |
| wide | Compact | 5 | 1,134 | 7,081 | 4,253 | 79.5 | 318.1 | 8.9 |
| tail16 | Compact | 5 | 1,207 | 881 | 233 | 18.1 | 17.2 | 1.5 |
| tail128 | Compact | 5 | 1,207 | 4,629 | 1,037 | 49.3 | 58.0 | 1.5 |
| tail1024 | Compact | 5 | 1,207 | 31,641 | 6,461 | 253.2 | 353.2 | 1.5 |

The arena optimizer already removes much of the cost of packaging
frames. Compact helps most when entire descriptions are dead. For
identity it shrank the printed term from 7,464 to 145 bytes while
all three tapes had 19 instructions. For fan16 it still produced
46,255 bytes and took about 72 ms to generate and print, then 51 ms
to parse and prepare. Cache prepared predictors across records.

The adapter runs Haskell traversal with the earlier Always/Scan accounting
term. It computes the survivor forecast and omits the separate work,
dispatch and bank report. Its time is measured once per case and repeated
across modes. This comparison cannot isolate transfer cost. The portable
arena version overtook it on fan16 but lagged on most small blocks.

The [driver](BlockStudy.hs) uses GHC 9.12.4.20261102 with -O1, fixed
order and one input per timing row. Execution uses the median CPU time
of five warmed batches. Bytes are cumulative GHC allocation per call.
Generation and preparation are individual CPU samples. Arena calls include
setup of a 4,096-cell arena with eight-word banks, input loading and
result decoding. The modeled step uses capacity 65,536 and allowance 32.
Measured fresh allocation equaled the predicted bound in all 54 rows.
The wide product and tail1024 each collected once in the test arena.
These samples establish neither peak host memory nor a general speedup.

## Why mixed trees are expensive

A boundary numeral has as many nodes as right-spine links. Multiplication
by one gives the length, so the generator can identify this case cheaply
and count bits by repeated halving. In the tail tests the state is
(1, n) and the input is 1. The extra head defeats the equality test.
The fallback spineInfo visits every logical link to find the last
nonzero head. Storage traversal can repeat this work inside subtrees.
Even a single immediate suffix can make the predictor impractical.

The [compressed subtree study](SurveyStudy.md) tests this shortcut by
tracking the difference between the exact node count and the sum of
discovered spine lengths. It also measures the cost of preserving exact
counts through projections and arithmetic. Branch joins and loop-carried
descriptions remain open.

## Reproduction

The driver checks 5,766 serialized comparisons across three modes and
two capacity and allowance settings against the Haskell dispatch and
survivor predictors, the intrinsic interpreter and the flat arena. Small
probes also use defining terms without intrinsics. The 18 benchmark
cases check the original and generated tapes at the predicted instruction
limit and one below, plus sufficient allocation and bank width. Cases
include shared trees, mixed prefixes and values around word boundaries.

~~~sh
sh experiments/run-block-study.sh > /tmp/blocks.csv
diff -u experiments/BlockStudy.csv /tmp/blocks.csv
sh experiments/run-block-study.sh timing > /tmp/block-timing.csv
sh experiments/run-block-study.sh core sum > /tmp/sum-predictor.core
~~~
