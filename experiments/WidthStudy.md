# Counting numeral storage in chunks

**Use Word16Width for the next predictor experiment.** Across 129
workloads it reduced dispatch on 42 and tied on 87. SquareWidth won
on more inputs but regressed on 38, by up to 2.8%. The original
FreeHeads remains useful for comparison when setup costs dominate.

## Why four divisions suffice

The [previous predictor](FrontStudy.md) divided by two until the
quotient vanished and converted the bit count to storage. The arena
stores values below 2^63 directly. From 2^63 through 2^64 − 1 it
charges one limb. Every further group of up to 64 bits adds one limb.

The [new term](BlockPrediction.hs) repeatedly divides the input by
65,536. After three divisions the intermediate quotient is the input
shifted right by 48 bits. On the first trip, comparing this quotient
with 32,768 decides exactly whether the input reaches 2^63. The fourth
division leaves the input shifted right by 64 bits. A nonzero result
guarantees that the first trip charged a limb and that another trip
is needed. Every such additional trip charges one limb, even for a
final group containing just a single bit. The loop stops when the
quotient vanishes. On structured inputs the arithmetic uses the
right spine length, as in the original term.

The [experimental generator](BlockPrediction.hs) starts with FreeHeads
and replaces the closed width term throughout the generated predictor,
including inside survey helpers. It matches entire sequences of core
operations within a composition. This isolates the change from the
planner and keeps the baseline available. Production is unchanged.

* ByteWidth uses eight divisions by 256 per trip. The first test
  compares the quotient after seven divisions with 128.
* Word16Width uses four divisions by 65,536. Both variants keep the
  original shortcut for values below 64.
* GuardWidth uses the same four divisions and raises the shortcut to
  4,096, paying one additional multiplication up front.
* SquareWidth squares four twice to get 256, then uses that value for
  both the shortcut and the larger constants needed on the slow path.

In the initial version a direct division of 65,536 by two made a
small test exceed 30 seconds when arithmetic intrinsics were disabled.
The defining division uses repeated subtraction. Halving 256 instead,
multiplying by 256 and doubling the result gives the two constants
without that expense. The same twelve tests then completed in about
0.02 seconds locally.

## Measurements

The [dispatch counts](WidthStudy.csv) measure the generated predictor
at capacity 65,536 and allowance 32. Repeated-value rows reverse a list
of 16 copies. The mixed list begins with a wide numeral followed by a
zero, forcing a survey restart.

| Program | FreeHeads | ByteWidth | Word16Width | GuardWidth | SquareWidth |
|---|---:|---:|---:|---:|---:|
| Reverse 32 | 15,907 | 15,907 | 15,907 | 15,944 | 15,782 |
| Reverse 128 | 61,832 | 61,832 | 61,832 | 61,965 | 61,323 |
| Sum 12 | 94,832 | 94,337 | 94,247 | 93,857 | 92,707 |
| Fibonacci 7 | 146,813 | 141,981 | 141,447 | 138,089 | 138,243 |
| Mixed | 6,218 | 4,301 | 4,244 | 4,260 | 4,219 |
| Repeated 2^63 − 1 | 19,642 | 9,274 | 9,178 | 9,215 | 9,085 |
| Repeated 2^63 | 31,610 | 10,362 | 10,170 | 10,223 | 9,949 |
| Repeated 2^128 | 54,490 | 12,666 | 11,642 | 11,695 | 11,421 |
| Repeated 2^256 | 99,546 | 14,970 | 13,114 | 13,167 | 12,893 |

For 16 heads equal to 2^63, the [profile](WidthProfile.csv) shows
that Word16Width cut entry survey dispatch from 12,177 to 1,457.
In the body, 16 width calls took 16 loop iterations in total, down
from 1,024. Their loop dispatch fell from 11,280 to 464.

In the [local timing sample](WidthTiming.csv) warm arena prediction
for that input fell from 0.549 to 0.200 ms. Generation through
preparation rose from 36.4 to 40.3 ms. At those rates, reusing a
prepared predictor for about twelve runs recovers the extra setup.
On reverse 32, warm prediction stayed near 0.25 ms while preparation
including generation rose from 37.4 to 41.6 ms. These timings cover
the predictor separately from executing the source program.

[Peak cells](WidthSpace.csv) with collection at every allocation
increased on four Word16Width cases by at most two cells. On the
other cases they were unchanged.

On the 2^256 probe, fresh cells fell from 87,317 to 6,485 and
collections at capacity 4,096 fell from 22 to one. Warm arena time
fell from 11.03 to 0.89 ms. The prepared reverse predictor grew
from 3,798 to 4,423 instructions. Investigate whether sharing setup
between width calls can reduce this code growth without imposing
extra work on paths that only encounter small values.

## Verification

The [driver](WidthStudy.hs) passed 15,250 direct width comparisons
on numbers and structured spines, 12 direct tests without intrinsics,
and 21,588 serialized repeat comparisons. It covers powers of two
through exponent 257 and selected boundaries up to exponent 1,024.
All 112 shared FreeHeads [benchmark rows](WidthStudy.csv) reproduced
exactly. All 625 totals from the main and [scaling profiles](WidthScale.csv)
matched the corresponding benchmark rows.

~~~sh
sh experiments/run-width-study.sh > /tmp/width.csv
diff -u experiments/WidthStudy.csv /tmp/width.csv
sh experiments/run-width-study.sh profile > /tmp/width-profile.csv
sh experiments/run-width-study.sh scale > /tmp/width-scale.csv
sh experiments/run-width-study.sh space > /tmp/width-space.csv
sh experiments/run-width-study.sh timing > /tmp/width-timing.csv
~~~
