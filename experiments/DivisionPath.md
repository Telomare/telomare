# Does clearing division keys slow down sums?

Keep the [rotating division prototype](Reuse.md) for further work and
drop the proposed dispatch split. The wide sum slowdown recurred with
the original arithmetic path and even when the program discarded its
input. A separate arithmetic path adds complexity without fixing it.

## Whole programs

The [split patch](DivisionPath-split.patch) applies over rotation. At
preparation time it scans the tape for PDivmod, including untaken arms.
If present, every Compute uses the cache-aware path so intervening
operations always invalidate the keys. Otherwise the same source is
specialized with reuse disabled, removing the store and wide division
guard. Dispatch entry and collection still invalidate the keys.

[CLI medians](DivisionPathCLISummary.csv) in microseconds per record.
The product uses eight inputs. Sum and sum of squares use 32.

| Program | Input bits | Base | Rotate | Split |
|---|---:|---:|---:|---:|
| Sum | 256 | 129.32 | 129.33 | 129.01 |
| Product | 256 | 83.25 | 83.14 | 83.27 |
| Sum of squares | 256 | 149.13 | 150.41 | 149.30 |
| GCD | 256 | 52.29 | 42.89 | 43.15 |
| Sum | 1024 | 508.55 | 518.78 | 519.60 |
| Product | 1024 | 484.69 | 484.36 | 489.18 |
| Sum of squares | 1024 | 642.02 | 657.11 | 655.10 |
| GCD | 1024 | 417.22 | 333.83 | 333.42 |

Rotation saved 18.0% and 20.0% on GCD, winning all 24 rounds.
The 1024-bit sum cost 10.23 µs more per record, and the sum of squares
cost 15.09 µs more. Both slowdowns persisted with split.

## Separate arithmetic from the rest of the run

[Dispatch measurements](DivisionPathDispatchSummary.csv) exclude
compilation, parsing, output and reclamation. On fixed 1024-bit inputs
the sum took 39.29 µs for base, 37.89 for rotate and 37.48 for split.
Product and mixed execution were also slightly faster with rotation.
Split added 2,176 host bytes per 32-element sum relative to rotate.

A [test-only probe](DivisionPath-probe.patch) switches the prepared
jumps in a single executable via DIVISION_PATH for division-free tapes.
Plain uses the original arithmetic path, clear adds the invalidation
store, and reuse includes the division guard too. The 1024-bit sum
took 38.85, 38.43 and 38.33 µs respectively. Across all six workloads
clear ranged from −1.79% to +0.64% against plain. These are distinct
compiled functions sharing one executable. Small differences can still
reflect code placement. There is no evidence of a large store penalty.

[Discard](DivisionPathDiscardSummary.csv) feeds the same random lists
to a step that returns zero. On the 1024-bit sum stream, base took
442.08 µs and rotate 452.97 µs, a 10.89 µs gap without any additions.
On the sum-of-squares stream the gap was 11.77 µs. These separate
medians give scale only. Discard includes startup, parsing, session
management, trivial dispatch and output.

A [second discard panel](DivisionPathWorkSummary.csv) pairs base and
rotate with the modified Workspace alone and the baseline Machine.
That control was 1.58% and 0.91% slower on the two 1024-bit streams,
winning five of twelve rounds on each. Rotation lost 3.43% and 1.89%
in the same panel. The workspace result is weak and fails to explain
the whole difference. Neither control identifies a particular parser
loop or establishes a code alignment effect.

## Verification and next experiment

Split passed the arena suite and matched all 190,814 baseline rows
including the reuse cases. All 576 timed CLI batches matched Python
or the expected zero. Each CLI panel used seeds 7 and 8, six rounds
per seed, rotating order and reversing it for the second seed. Dispatch
uses six rotated rounds of the execution profiler's seven-sample burst
median with preloaded inputs, checked against the evaluator. The CSV
delta column uses base as reference for standalone builds and plain
for the three probe paths. Positive means slower.

GHC 9.12.4.20261102, -O1. From the repository root run

~~~sh
DIVISION_CPU=3 bash experiments/run-division-path.sh /tmp/division-path
~~~

The next useful test is to time parsing alone on these lists, separating
decimal conversion from input delivery and arena construction. Compare
the same binaries across short and long decimal tokens. This should
show whether the cost scales with digits, limb count or record count
before changing the parser or integrating rotation.

[The input follow-up](ParseCost.md) separates parsing from decimal arithmetic and tests link sensitivity.
