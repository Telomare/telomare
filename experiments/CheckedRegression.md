# Does the final-pair shortcut slow down checked streams?

The [shortcut](CheckedPair.patch) is now integrated. The
[initial profile](CheckedProfile.md) found slower counter and gcd streams.
I reproduced a slowdown in standalone GHC builds. Its direction changed
with code placement, and the ordinary Cabal build showed no slowdown.
Selecting the planner once inside a single executable put the median
difference within 0.22% on both streams.

## Paired results

Each percentage is the median of 12 paired wall-time changes, calculated
as 100 × (candidate / baseline − 1). Positive is slower. The range gives
the third and tenth ordered changes to show the spread. The CPU column
uses the same calculation with CPU times.

| Build | Program | Records | Wall change | Middle range | CPU change |
|---|---|---:|---:|---:|---:|
| Standalone GHC | counter | 20,000 | +3.75% | +3.06 to +4.06% | +3.72% |
| Standalone GHC | gcd | 20,000 | +0.91% | +0.55 to +1.48% | +0.90% |
| Same executable | counter | 100,000 | −0.06% | −0.26 to +0.17% | −0.04% |
| Same executable | gcd | 100,000 | +0.21% | −0.21 to +0.69% | +0.21% |
| Cabal | counter | 100,000 | −0.11% | −0.27 to +0.61% | −0.11% |
| Cabal | gcd | 100,000 | −1.43% | −2.11 to −0.96% | −1.47% |

Both standalone candidates were slower in every pair. In the same
executable the allocation difference was identical at zero and 100,000
records, saving 26,288 bytes on counter and adding 264 bytes on gcd.
The shortcut applies to counter. Gcd still invokes the original planner.
There is no evidence here of added per-record allocation or a consistent
throughput penalty. The Cabal gcd improvement could also depend on layout.

The startup benefit persisted. At EOF without input, median Cabal process
time on sumlist fell from 17.076 ms to 3.092 ms. Within the same executable
the runtime clock measured 15.301 ms and 1.379 ms. The two clocks have
different scopes. Both comparisons saved about 14 ms before the first record.

## Layout controls

In the standalone build, the candidate shifted the parser, checked
advance and chunk reader by 336 bytes. The prediction loop kept its
address. The [addresses](CheckedAddresses.csv) show a different link
order in the Cabal build. Of those four functions only the chunk reader
moved in that build.

I relinked the standalone objects with 0, 16, 32 or 48 padding bytes at
the end of the planner. A third variant retained the original planner
and added another 336 bytes so all four observed function addresses
matched the candidate. Each row uses nine paired trials on 20,000 records.
The offset-zero relink is a separate run from the original build above.

| Added bytes | Counter vs original | Counter vs matched | Gcd vs original | Gcd vs matched |
|---:|---:|---:|---:|---:|
| 0 | +1.66% | +1.15% | +0.81% | +0.32% |
| 16 | +2.12% | −0.15% | +1.69% | +0.17% |
| 32 | −1.32% | −0.54% | +0.35% | −0.02% |
| 48 | −0.22% | +0.32% | −0.83% | +0.59% |

This experiment shows sensitivity to placement. It cannot identify a
particular instruction or cache effect. The single-executable control
also keeps the rest of the binary identical. It reads a selector once
before preparation and passes it to the staging decision. No lookup or
extra branch is added inside the record loop.

## Reproduction

~~~sh
REGRESSION_CPU=3 experiments/run-checked-regression.sh /tmp/checked-regression
~~~

The [build script](run-checked-regression.sh) builds the integrated
shortcut as `pair` and reverses the patch in a temporary directory for
`base` and `aligned`. It assumes Linux x86-64, GNU
binutils, GHC with the link order checked by the script, Cabal and Python 3.
Set `PYTHON` to choose a Python executable. This run used GHC
9.12.4.20261102, an AMD Ryzen 9 9950X and logical CPU 3.

The [driver](CheckedRegression.py) repeats the original records, 1 and
(55,34), with checked mode, default arena limits, a work cap of 1,000,000,
a space cap of 1 MiB and an array cap of 16 MiB. Each group has an untimed
warmup, then rotates the first variant and shuffles groups. Every output
matched the original byte for byte. The [456 measurements](CheckedRegression.csv)
include GHC runtime CPU and wall microseconds and allocated bytes for
standalone builds. The standard Cabal executable disables RTS statistics,
so its rows use child process CPU and elapsed wall time including launch.
Compare variants within each group. These are local observations on two
workloads, with no guarantee for other compiler versions or CPUs.
