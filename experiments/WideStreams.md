# Wide GCD across varied input streams

See [GCD scaling](GCDScaling.md) for the follow-up profiles and fuel control.

The [first study](WideGCD.md) identified two independent changes.
[Numeric](WideGCD-numeric.patch) bypasses ordinary tree handling on wide
numeric division. [Guard](WideGCD-guard.patch) uses subtraction when the
quotient is provably one. [Unit](WideGCD-unit.patch) combines both.
Base is the arena with strict immediate arithmetic already integrated.
Digits is the interpreter.

## Results

All 1,000 CLI batches matched Python's math.gcd byte for byte. The checks
covered 151,320 generated input records across four seeds and 3,783,000
outputs including repeated timing runs.

The table reports median milliseconds per batch in the larger repeat.
The final two columns give the percentage of baseline time saved by the
combined patch in each run. Negative savings mean a slowdown.

| Stream | Base | Numeric | Guard | Unit | Digits | First saving | Repeat saving |
|---|---:|---:|---:|---:|---:|---:|---:|
| bits128 | 129.94 | 126.12 | 132.69 | 127.07 | 89.42 | 1.65% | 2.21% |
| bits256 | 138.91 | 135.12 | 144.82 | 136.10 | 72.94 | 2.80% | 2.02% |
| bits512 | 156.27 | 152.73 | 162.60 | 154.67 | 59.88 | 2.05% | 1.03% |
| bits1024 | 185.48 | 182.30 | 191.43 | 183.82 | 48.11 | 1.15% | 0.90% |
| mixed | 191.28 | 185.36 | 196.45 | 187.49 | 83.59 | -0.24% | 1.98% |
| skew | 89.76 | 88.97 | 89.66 | 88.56 | 95.53 | -2.11% | 1.33% |
| exact | 73.54 | 73.52 | 73.15 | 72.29 | 61.18 | -2.61% | 1.70% |
| ones | 100.81 | 97.03 | 95.45 | 91.98 | 53.31 | 6.63% | 8.75% |
| twos | 177.55 | 171.58 | 188.09 | 175.81 | 84.46 | 6.21% | 0.97% |
| small | 92.32 | 92.18 | 92.35 | 91.75 | 98.06 | 1.35% | 0.62% |

## Decision

Keep the combined patch experimental. On the four random equal-width
streams and mixed widths, numeric beat unit in 41 of 50 paired repeat
rounds. In the initial run they split those rounds 24 to 26. Numeric
alone saved 1.7–3.1% against base in the repeat, but its initial
128-bit batch was 11% slower than base. The initial slowdowns for unit
on skew and exact reversed in the repeat. Small differences are sensitive
to conditions.

The strongest repeatable benefit is concentrated in the ones stream.
Unit beat numeric in all 20 paired rounds there. About 93% of its positive
wide quotients qualify, compared with about 40% on the random streams.
Guard alone slowed all four equal-width streams in both runs. The cost
of testing for the shortcut matters even when the test often succeeds.

Numeric is the better candidate for a general-purpose change if we
pursue division further. My next priority would be profiling the 1,024-bit
stream. Even the fastest arena variant took 3.8 times the interpreter's
time in the repeat. Measure wide fuel decrements, cell installation and
division separately as operand width increases. The earlier
[loop fuel profile](LimbStudy.md) found that the fuel can remain wide
long after the arithmetic operands shrink.

## Method

[WideStreams.py](WideStreams.py) generates deterministic input files for
[Euclid's algorithm](../examples/gcd.surface). Each process reads a varied
batch. The timed interval includes startup, parsing, execution, collection
and output. Input generation, output comparison and compilation are outside
the timer. All five engines use the same file in a round. Every engine
occupies each position once per seed. The second seed reverses the stream
order and rotation direction.

* The four equal-width batches use independent operands with the top bit
  set. Mixed widths are sampled independently from 32 through 768 bits.
* Skew uses a 512-bit dividend and a 32-bit divisor. Exact uses a product
  of two 128-bit integers divided by one factor. Small uses two 60-bit
  inputs and never needs wide division.
* Ones and twos work backwards from a random 16-bit common factor for
  160 to 240 recurrence steps. This makes the quotient predictable while
  varying chain length and output. The final steps on small operands are
  outside the wide path.

The coverage calculation replays Euclid independently. Its denominator
counts positive quotients with dividends of at least 2⁶³. Initial swaps
do not qualify. A hit requires the leading base-2³² digit of the dividend
to be less than twice the divisor digit at that same position. Every hit
is checked against the full values.

The first run used seeds 1 and 2. The repeat used seeds 3 and 4, doubled
each batch and pinned the driver and child processes to logical CPU 3.
The two runs reused the same GHC 9.12.4.20261102 binaries built at -O1.
Each reported time is the median of ten batches per engine. Savings use
the ratio of medians within each run. A win compares the two elapsed
times in the same round. These are local measurements on one machine.
The repeat changes several conditions together, so differences between
runs cannot be attributed to any one change.

## Reproduction

Run from the repository root with GHC, patch and Python 3. The runner
applies the candidate patches only in temporary directories. Set PYTHON
to the interpreter path if needed. The commands below rebuild the same
variants for each run. Select an available CPU for the repeat.

~~~sh
bash experiments/run-wide-gcd.sh streams > first.csv
WIDE_REPEAT=1 taskset -c 3 bash experiments/run-wide-gcd.sh streams > repeat.csv
python3 experiments/WideStreams.py --summary < first.csv
python3 experiments/WideStreams.py --summary < repeat.csv
~~~

The [initial timings](WideStreams.csv) and [repeat timings](WideStreamsRepeat.csv)
include every sample and the order in which it ran. The [initial summary](WideStreamsSummary.csv)
and [repeat summary](WideStreamsRepeatSummary.csv) include both seed results
and paired win counts.
