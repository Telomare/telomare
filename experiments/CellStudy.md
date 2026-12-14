# Instruction decoding and cell installation

**The arena now uses the [combined implementation](Cell-both.patch).**
On this machine the seven CLI batches took 3–12% less
time, including 12% less for Fibonacci 14 and 11% less for Fibonacci GCD.
The main tradeoff is a small amount of unchecked indexing for a fixed
internal counter array. The baseline
is the integrated [compact limb implementation](LimbStudy.md).

## What the updated profile shows

The [profile](CellCentres.csv) used 3,000 records per wide GCD input.
On Fibonacci GCD the dispatcher's transfers outside arithmetic fell
from 190 loads and saves per record to one each. Wide decrement now
has its own cost centre.

| Phase | Fibonacci GCD | Mixed GCD |
|---|---:|---:|
| Dispatch excluding named operations | 26.18% | 27.18% |
| Wide decrement | 16.47% | 11.56% |
| Cell installation | 14.83% | 12.41% |
| Division | 9.26% | 6.49% |

These are shares of classified samples with profiling enabled. Dispatch
includes frame traffic, branching and loop management. Removing one
layer of instruction decoding only addresses part of that work.

## What changed in the experiments

* [Jump](Cell-jump.patch) moves the five simple operations into distinct
  tape constructors. Each has one program counter and costs one instruction.
  The recursive executor retains the original operation decoder. This
  duplicates a small amount of code and both paths must agree when new
  primitives or operand forms are introduced.
* [Meter](Cell-meter.patch) specializes access to the ten fixed counters
  used by allocation, collection and reporting. Only readMeter and setMeter
  use Data.Array.Base unsafeRead and unsafeWrite. The array is private,
  allocated once with bounds 0 through fromEnum (maxBound :: Meter).
  The only offset is fromEnum of the closed, derived enumeration Meter.
  This makes each offset valid by construction. Retain that invariant
  if the meter layout changes. Arena payloads, free-list addresses,
  instruction indices, frames and input buffers retain their checks.
* [Both](Cell-both.patch) combines the changes. Its executable was
  4,013,080 bytes compared with 4,020,288 for the baseline.
* [Reuse](Cell-reuse.patch) keeps all checks. It reads the free-list
  head again only after a collection. This seemingly cheaper alternative
  increased allocation in the hot loop.

## Prepared execution

[Median CPU microseconds per call](CellStudy.csv) with preparation,
parsing, serialization and reclamation between bursts excluded.

| Workload | Base | Jump | Meter | Both |
|---|---:|---:|---:|---:|
| 2,048 back edges | 15.24 | 15.48 | 15.17 | 15.57 |
| 2,048 compressed pairs | 26.20 | 26.12 | 26.09 | 26.24 |
| 2,048 allocated pairs | 39.55 | 38.80 | 35.08 | 34.94 |
| Reverse 64 | 5.58 | 5.62 | 5.20 | 5.08 |
| Fibonacci 14 | 398.52 | 398.28 | 396.95 | 373.55 |
| Fibonacci GCD | 42.68 | 41.82 | 39.49 | 39.97 |
| Three-limb fuel | 9.97 | 9.76 | 8.67 | 8.74 |

The two pair loops execute the same number of instructions. The
improvement appears when they actually allocate cells. The isolated
back-edge loop was 2% slower with both changes. The combined candidate
matched baseline prepared Haskell allocation on every workload.

## Whole CLI

[Median elapsed milliseconds per batch](CellCLI.csv), ten rounds with
rotating order. These include startup, compilation of the source program,
session overhead and I/O. Some builds ran concurrently. Small differences
can reflect noise or changes in compiler code layout.

| Workload | Records | Base | Jump | Meter | Both | Digits |
|---|---:|---:|---:|---:|---:|---:|
| Small GCD | 12,000 | 33.23 | 34.03 | 31.98 | 30.71 | 31.64 |
| Wide GCD | 5,000 | 32.19 | 32.07 | 31.40 | 30.63 | 25.96 |
| Mixed GCD | 1,500 | 27.52 | 27.56 | 25.83 | 25.51 | 20.02 |
| Fibonacci GCD | 500 | 32.33 | 31.42 | 29.10 | 28.88 | 16.67 |
| Sum 16 | 3,000 | 29.07 | 29.04 | 27.76 | 26.53 | 36.38 |
| Reverse 64 | 2,000 | 68.96 | 68.84 | 66.57 | 66.82 | 63.76 |
| Fibonacci 14 | 300 | 144.57 | 140.49 | 138.66 | 127.07 | 137.61 |

The [separate check of reuse](CellReuse.csv) found 65,888 Haskell bytes
per 2,048 allocated pairs, up from 352. That is 32 extra bytes per pair.
In [eight rotating CLI rounds](CellReuseCLI.csv), reuse was slower on
all seven medians. Meter again helped, including 31.26 to 28.19 ms on
Fibonacci GCD. I would leave the free-list read alone.

## Correctness and reproduction

All four experimental builds passed the arena suite and matched the
baseline on 32,640 [limb cases](LimbChecks.hs) each. The combined build
also matched 25,136 full session traces including results, refusals and
policy-specific counters. The [prepared harness](CellStudy.hs) checked
exact instruction limits, one instruction short and reference results.
The 14 rows matched for instruction, pair, limb, collection and sweep
counts. All 574 timed CLI batches matched digits output.

The [runner](run-cell-study.sh) builds production as `both` with GHC -O1.
It reverses the combined patch in temporary copies for the baseline
and the other variants.
The profiling command additionally requires GHC profiling libraries and jq.

~~~sh
cabal build --offline exe:newlang
bash experiments/run-limb-centres.sh
bash experiments/run-cell-study.sh check
bash experiments/run-cell-study.sh sessions
bash experiments/run-cell-study.sh profile
bash experiments/run-cell-study.sh cli
bash experiments/run-cell-study.sh check reuse
bash experiments/run-cell-study.sh profile reuse
bash experiments/run-cell-study.sh cli reuse
~~~

Fibonacci GCD remains 1.73 times as slow as digits in the combined
comparison. The next question is how much dispatch work can be removed
by combining frequent instruction sequences while retaining exact fuel,
instruction-limit and collection behavior on every exit.
