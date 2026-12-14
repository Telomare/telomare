# Arena versus interpreter after division rotation

The integrated arena won all 40 paired standard CLI trials against each
interpreter model. Its geometric mean time ratio against digits was 0.780
across the five standard cases, with equal weight per case. The gap
depends strongly on arithmetic and input size.

Median microseconds per record, eight batches per engine. CLI elapsed
times include startup, compilation, input, execution and output. The
[standard driver](run-default-study.sh) also measured a smaller parser
configuration, omitted here. All 160 [standard batches](ParityStandard.csv)
matched reference output. The last column uses a separate [execution
profile](ParityExecution.csv) with prepared inputs and no host I/O.
It divides flat dispatch time by digits evaluator time. Lower is better.

| Standard case | Reference | Digits | Arena | Execution ratio |
|---|---:|---:|---:|---:|
| Counter | 1.156 | 1.083 | 1.065 | 0.90 |
| GCD (55,34) | 12.568 | 3.985 | 3.658 | 0.73 |
| Sum 16 | 44.622 | 11.731 | 6.262 | 0.59 |
| Reverse 64 | 31.755 | 31.315 | 27.323 | 0.85 |
| Fibonacci 7 | 50.837 | 20.015 | 13.712 | 0.52 |

For wide arithmetic the [additional driver](ParityWide.py) compares
the two engines with numeric intrinsics. The reference interpreter
expands arithmetic into core operations and was omitted here. All
176 [additional batches](ParityWide.csv) matched the Python expectations.
The two seeds use opposite workload order, alternating engines each round.

| Additional case | Digits | Arena | Arena / digits |
|---|---:|---:|---:|
| GCD 60-bit | 6.29 | 4.44 | 0.71 |
| GCD 128-bit | 14.07 | 14.85 | 1.05 |
| GCD 256-bit | 28.25 | 38.01 | 1.35 |
| GCD 512-bit | 58.27 | 103.17 | 1.77 |
| GCD 1024-bit | 120.70 | 303.69 | 2.52 |
| GCD exact multiples | 7.19 | 6.79 | 0.94 |
| Sum 32 × 256-bit | 143.14 | 84.12 | 0.59 |
| Sum 32 × 1024-bit | 638.10 | 338.96 | 0.53 |
| Sum of squares 32 × 1024-bit | 641.87 | 469.26 | 0.73 |
| Product 8 × 1024-bit | 158.50 | 423.22 | 2.67 |
| Discard 32 × 1024-bit | 613.09 | 280.91 | 0.46 |

The product produces a roughly 8192-bit result. Isolate multiplication
from decimal output before assigning the product gap to either.
The GCD result is usually small, making long wide division chains a
useful next target. The figures are local to GHC 9.12.4.20261102 and
these input distributions. They exclude cost prediction and reporting.

~~~sh
cabal build --offline exe:newlang
tmp=$(mktemp -d)
taskset -c 3 bash experiments/run-default-study.sh > "$tmp/standard.csv"
PYTHONDONTWRITEBYTECODE=1 taskset -c 3 python3 experiments/ParityWide.py "$tmp" "$(cabal list-bin --offline exe:newlang)" > "$tmp/wide.csv"
taskset -c 3 bash experiments/run-execution-profile.sh timing > "$tmp/profile.csv"
~~~
