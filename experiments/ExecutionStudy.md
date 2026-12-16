# Arena execution performance

**Keep the existing arena limits.** Reusing the parser stack removed
the large per-record cost of the default 65,536 slots. Handling small
decimal values directly brought the counter close to the default
interpreter. The arena now wins three of the five comparisons against
the default, with a smaller advantage against the digits interpreter
on just one workload. Keep the interpreter as default while the
[admission and cost work](DefaultStudy.md) remains open.

## End-to-end results

Median elapsed milliseconds per batch, lower is better. Before comes
from the [default review](DefaultStudy.csv). The remaining columns
use the [new samples](ExecutionStudy.csv). The interpreter columns
come from the final round of measurements with the same build.

| Workload | Records | Arena before | Parser reuse | + Decimal | + Inlining | + CLI read | Reference | Digits |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Counter | 30,000 | 786.49 | 72.77 | 38.19 | 38.04 | 38.15 | 35.94 | 33.86 |
| GCD | 1,500 | 47.71 | 10.18 | 8.30 | 8.13 | 8.10 | 19.05 | 6.74 |
| Sum 16 | 3,000 | 115.14 | 44.08 | 38.19 | 37.33 | 35.34 | 129.33 | 36.09 |
| Reverse 64 | 2,000 | 139.31 | 90.39 | 82.85 | 81.88 | 76.23 | 63.08 | 64.08 |
| Fibonacci 7 | 1,000 | 55.45 | 29.95 | 28.69 | 27.00 | 27.62 | 50.47 | 20.48 |

The CSV stage numbers 1 through 4 follow the four cumulative arena
changes from left to right. Each stage ran the [same driver](run-default-study.sh)
with one warmup and eight timed batches per configuration and workload,
rotating their order. Each batch starts a process, compiles source,
reads records, runs steps and flushes output to a file. All 640 timed
batches matched reference stdout byte for byte. Prediction was disabled.
These are local samples on GHC 9.12.4.20261102. Small timing differences
are sensitive to noise. The stages were measured sequentially.

## What changed

1. [Session](../arena/Backend/Arena/Session.hs) allocates the parser once,
   before seed loading. Its lock serializes later uses. Every parse
   starts at depth zero and each push writes both arrays before advancing
   the depth. Stale addresses outside the active stack are never read or
   traced, including after a callback exception. Standalone parse calls
   still allocate their own workspace. With reuse alone the counter took
   72.77 ms at 65,536 slots and 73.31 ms at 128.
2. [Boundary](../arena/Backend/Arena/Boundary.hs) checks each decimal
   digit before multiplying. On reaching 2^63 it moves the preceding
   prefix into the arithmetic bank and processes the crossing digit
   there. Wide values retain checked multi-word arithmetic. Immediate
   output takes at most 19 digits. A scalar immediate needs neither the
   decimal buffer nor the traversal memo. The output budget is checked
   before calling the sink for every kind of result.
3. [Machine](../arena/Backend/Arena/Machine.hs) asks GHC to inline the
   simple operation handler and the dispatch loop's local step function.
   This preserves tape layout, instruction charging and root maps.
4. [ArenaHost](../app/ArenaHost.hs) reads each character directly,
   treating only end-of-file as the end of an unterminated line.
   Other input exceptions propagate. The same path drains refused lines.

In separate counter runs with GHC's `+RTS -s`, cumulative heap allocation
fell from 18,126,267,400 to 245,524,296 bytes. A session now retains
nine bytes of array payload per parser slot, or 576 KiB at default
capacity, even while idle. Sampled maximum residency rose from 1.79 MB
to 2.32 MB. Each run had only two residency samples. Neither statistic
establishes a physical memory bound.

## Checks and next step

The [session tests](../test/arena/SessionChecks.hs) cover parser reuse
after a seed, full stack, malformed input, interrupted nested read and
scratch exhaustion. They also cover leading zeros, decimal boundaries,
scalar and list output, parser peak reset and zero slots. Existing tests
exercise forced collection, output preflight and commit after flush.

Next, measure prepared flat execution separately from the session and
CLI on reverse and Fibonacci. Compare the same results and instruction
limits before changing dispatch or collection. Reverse moves many bytes
per record while Fibonacci does substantial computation with tiny I/O.
That difference should help locate the remaining costs.
The [execution profile](ExecutionProfile.md) follows up on these cases.

~~~sh
cabal test --offline all
cabal build --offline exe:newlang
bash experiments/run-default-study.sh > /tmp/execution-current.csv
awk 'BEGIN {for(i=0;i<30000;i++) print 1}' |
  "$(cabal list-bin --offline exe:newlang)" run examples/counter.surface --backend arena +RTS -s > /dev/null
~~~
