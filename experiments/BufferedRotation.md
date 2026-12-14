# Division rotation after buffered input

The flat arena dispatcher now uses [division rotation](Reuse-rotate.patch).
Both builds use the [chunked CLI reader](Reader.md). Rotation retained the wide GCD improvement across four
additional link layouts. The earlier wide sum regression did not recur
in this panel.

## Integration verification

The [post-integration repeat](BufferedRotationIntegratedSummary.csv) used
the same inputs and symbol offsets. All [480 batches](BufferedRotationIntegrated.csv)
passed. Rotation reduced 1024-bit GCD time from 383.77 to 302.69 µs per
record on the default link, a 21.1% saving. It won all 40 paired
comparisons at that width across five layouts. The four relinks saved
19.96–20.55%. With only 256 cells the default link saved 16.9%.

The 1024-bit sum changes across relinks ranged from a 0.54% slowdown to
a 1.56% saving. One layout also slowed the sum of squares by 0.47%.
The earlier multi-percent regression did not persist. Programs without
division remain sensitive to link layout.

## Pre-integration results

Median microseconds per record including startup, UTF-8 input, execution,
formatting and output. Each row uses eight paired batches on the default
link, with two new seeds and alternating launch order. Positive savings
mean less elapsed time. See the [complete summary](BufferedRotationSummary.csv)
and [individual batches](BufferedRotation.csv).

| Workload | Baseline | Rotate | Saving |
|---|---:|---:|---:|
| GCD 128 bits | 18.55 | 15.06 | 18.8% |
| GCD 256 bits | 49.02 | 38.19 | 22.1% |
| GCD 512 bits | 133.14 | 103.19 | 22.5% |
| GCD 1024 bits | 385.10 | 303.41 | 21.2% |
| GCD 1024 bits, 256 cells | 432.41 | 357.30 | 17.4% |
| Exact multiples | 6.99 | 6.74 | 3.7% |
| Sum 32 × 1024 bits | 364.41 | 340.42 | 6.6% |
| Sum of squares, 32 × 1024 bits | 493.25 | 467.71 | 5.2% |
| Running counter | 1.117 | 1.128 | −1.0% |

Rotation won all 32 default-link wide GCD comparisons and all eight
small-arena comparisons. Collection invalidates the saved addresses,
so more frequent collection reduces opportunities. The [reuse probe](Reuse.md)
previously measured 86.2% hits on eligible 1024-bit divisions with 256
cells and 99.7% at default capacity.

## Which differences persisted?

[Earlier results](ParseCost.md) showed large timing changes from linking
alone. We therefore repeated four workloads at four additional layouts,
inserting 0, 16, 32 or 48 bytes after the application objects. The
[recorded addresses](BufferedRotationOffsets.csv) show that hGetChunk
moved while the application parser and host stayed fixed within each build.
The 0-byte relink also uses the explicit package list. Compare each
candidate to the baseline linked with the same recipe.

| Workload | Savings across four relinks | Faster pairs |
|---|---:|---:|
| GCD 1024 bits | 19.57% to 20.02% | 32/32 |
| Exact multiples | −0.51% to 0.49% | 13/32 |
| Sum 32 × 1024 bits | 0.12% to 0.99% | 23/32 |
| Sum of squares, 32 × 1024 bits | 0.01% to 0.98% | 23/32 |

Exact multiples perform one wide division with no subsequent reuse.
The two list programs have no division. Their default-link gains largely
disappeared on relinking. The counter split four wins apiece. The
60-bit GCD also sped up without entering wide division. Treat the
measured GCD savings as the effect of the complete build. The
[earlier control](ReuseColdSummary.csv) isolates the effect of avoiding
reloads more closely. These measurements cover one machine and compiler.

## Correctness and scope

All 480 timed CLI batches matched their expected output. Both builds
passed the CLI and arena suites. Results matched on 190,814 differential
rows, including 43,200 rotation-specific cases, and 159 streaming cases
with additional interactive pipe checks. The streaming comparison
normalizes the function name and traceback on malformed UTF-8.

The arena suite now includes the [alias and collection checks](../test/arena/ReuseChecks.hs).
They compare each flat result, refusal and set of arena counters with
the structured evaluator, which reloads both operands. The integrated
dispatcher uses three private machine words per arena for two weak
addresses and the order of banks B and D. Neither address is a root.
Any other operation that overwrites B or D must invalidate the entry
first. The dispatch split and strict decimal accumulator remain experimental.

## Reproduction

The [runner](run-buffered-rotation.sh) reverses the patch in a temporary
baseline, builds at -O1 and runs checks before the [timing panel](BufferedRotation.py).
The layout controls depend on GHC's verbose link output and GNU
binutils. Measured on x86-64 Linux with GHC 9.12.4.20261102 and
text 2.1.4. Set PYTHON if needed. From the repository root run

~~~sh
ROTATION_CPU=3 bash experiments/run-buffered-rotation.sh /tmp/buffered-rotation
~~~
