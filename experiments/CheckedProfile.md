# Checked arena startup and prediction costs

The [CLI study](CheckedCLI.md) found unusually slow startup on `sumlist`.
An empty input stream reproduces it. The integrated [planner change](CheckedPair.patch)
saves about 14 ms per launch on this program. For long streams, the larger
opportunity is the [simulated instruction loop](../arena/Backend/Arena/Prediction.hs).

## Startup

Median elapsed milliseconds for the runtime system, including source
compilation and session initialization. Zero records means EOF on startup.

| Program | Records | Ordinary | Checked baseline | Integrated shortcut |
|---|---:|---:|---:|---:|
| counter | 0 | 0.986 | 1.338 | 1.408 |
| gcd | 0 | 1.399 | 1.791 | 1.893 |
| sumlist | 0 | 1.231 | 15.685 | 1.734 |
| sumlist | 1 | 1.331 | 15.678 | 1.664 |

Of 281 GHC samples during checked `sumlist` startup, 235 fell under
[terminal staging](../arena/Backend/Arena/Planner.hs), 220 under
`Core.Build.optE` and 197 under [variable-use counting](../src/Core/Build.hs).
These costs overlap. The planner probes which child descriptions
survive pruning. Optimizing that probe counts uses in the remaining
expression for each let binding. The profiler recorded 1,818,901 entries
to `count` before a single record arrived.

The shortcut checks that the last top-level instruction is a pair
constructor defining the block result. The current Reuse scheduler preserves
order. A final constructor always records both child descriptions and no
later instruction can overwrite them. The staging decision is therefore
`Child`, including when the runtime result compresses to a numeral.
All other graphs retain the existing planner. This includes terminal
choices, projections and loop exits. The portable accounting term is unchanged.

The shortcut applies to `sumlist` and `counter`. The latter already has a
cheap plan. On `sumlist` it reduces startup allocation from 14,384,960 to
5,274,456 bytes. The difference stays exactly 9,110,504 bytes for one
record and for 20,000. This is a one-time saving.

## Long streams

| Program | Ordinary ms | Checked baseline ms | Integrated ms | Ordinary bytes/record | Checked bytes/record |
|---|---:|---:|---:|---:|---:|
| counter | 20.859 | 34.616 | 35.804 | 6,750 | 12,654 |
| gcd | 35.319 | 109.175 | 113.407 | 6,267 | 43,731 |
| sumlist | 64.410 | 240.948 | 229.766 | 10,256 | 90,248 |

Times include startup for 20,000 records. Allocation per record subtracts
the corresponding empty run and divides by 20,000. These are cumulative
GHC heap allocations, separate from model space and peak residency.
The shortcut leaves per-record allocations unchanged. Its binary took
3.4% longer for counter and 3.9% longer for gcd, which takes the fallback.
Repeat across binary layouts before attributing small throughput changes
to this preparation-only edit.

| Program | Snapshot and reclaim | Prediction | Simulated dispatch within prediction | Live dispatch |
|---|---:|---:|---:|---:|
| counter | 8.8% | 39.3% | 23.8% | 7.7% |
| gcd | 3.7% | 61.6% | 58.1% | 15.1% |
| sumlist | 3.6% | 60.1% | 56.0% | 16.3% |

Each percentage uses all sampled ticks in the baseline checked executable.
Simulated dispatch is included in prediction. Cost-centre instrumentation
changes allocation and inlining, so these shares guide further experiments.

**Next experiment.** Measure the cost of accumulating instruction, work,
width and allocation totals in the dispatch loop. The predictor currently
updates a strict record of four naturals through a mutable reference.
`Prediction.charge` accounted for 6.1% of gcd samples and 7.4% of sumlist samples.
There were 74 calls per gcd record and 174
per sumlist record. Compare an exact accumulator against the current
implementation with unchanged fuel cutoffs, reports and outputs.

## Reproduction

~~~sh
experiments/run-checked-profile.sh /tmp/checked-profile
~~~

The [runner](run-checked-profile.sh) needs GHC profiling libraries and
Python 3.9 or later. Set `PYTHON` to select an interpreter. The runner
reverses the patch in a temporary directory for the baseline (`checked`)
and uses the integrated sources for `pair`. Its staging trees and accounting
terms matched the original generator across 612 cases. The checked
suite reproduced 9,942 records and the CLI suite passed.

The [measurements](CheckedProfile.csv) used GHC 9.12.4.20261102 at
`-O1`. The [driver](CheckedProfile.py) records the GHC runtime's
`total_wall_seconds` in microseconds, excluding process launch and parent
wait overhead. It takes nine samples after one warmup per variant,
rotates the order and compares stdout for every timed run. Allocation
comes from the warmup. Inputs are 1, (55,34) and [1,2,3,4,5,6,7,8]
respectively, with default arena limits and successful demand logging off.

The [cost-centre data](CheckedCentres.csv) comes from separate runs
with `-prof -fprof-auto-top` and a 100 microsecond sampling interval.
Each inclusive count includes descendants once per ancestral label.
The selected centres overlap and omit unrelated operations.

The [regression check](CheckedRegression.md) repeats the counter and gcd
measurements with matched code addresses, a runtime planner selector and
the normal Cabal build.
