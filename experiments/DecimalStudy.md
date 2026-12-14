# Decimal conversion in the arena

**The arena now uses the [tight variant](Decimal-tight.patch).** It combines
nine-digit arithmetic with a single conversion and a smaller temporary
buffer for wide scalar output. In this study it improved the wide GCD
batch by 21% and the two echo batches by 31% and 56%.

## CLI results

Median milliseconds per batch. Base includes the integrated wide divider.
Chunk groups digits and avoids converting a scalar twice. Tight additionally
sizes the scalar buffer from the significant digits.

| Program | Records | Base | Chunk | Tight | Digits interpreter |
|---|---:|---:|---:|---:|---:|
| Small GCD | 12,000 | 33.17 | 33.22 | 33.28 | 31.52 |
| Wide GCD | 5,000 | 41.42 | 38.54 | 32.68 | 25.81 |
| Mixed GCD | 1,500 | 30.08 | 30.13 | 29.60 | 19.41 |
| Fibonacci GCD | 500 | 37.92 | 37.82 | 37.83 | 16.64 |
| Echo 2^128 − 1 | 5,000 | 39.97 | 33.03 | 27.56 | 18.33 |
| Echo 10^300 | 500 | 44.25 | 20.28 | 19.54 | 10.05 |

The GCD cases repeat the [division study](DivisionStudy.md). Only wide
GCD returns a wide scalar here. The other GCD timings changed little.
For Fibonacci GCD the digits interpreter is still 2.27 times faster.
Profile limb transfers and repeated arithmetic inside dispatch next.

## Boundary costs

Median nanoseconds per call on the same machine. Write includes checking
the complete output length before the sink receives its first character.

| Value | Parse base | Parse tight | Write base | Write chunk | Write tight |
|---|---:|---:|---:|---:|---:|
| 1234567 | 64 | 66 | 21 | 22 | 22 |
| 2^63 | 184 | 195 | 1,707 | 1,184 | 160 |
| Wide GCD result | 192 | 210 | 1,775 | 1,217 | 182 |
| Wide GCD input pair | 709 | 659 | 3,479 | 1,897 | 1,876 |
| 2^128 − 1 | 472 | 400 | 2,667 | 1,346 | 321 |
| 2^1024 − 1 | 9,137 | 4,517 | 48,681 | 4,715 | 4,209 |
| 2^4096 − 1 | 118,035 | 37,893 | 695,892 | 43,898 | 44,592 |
| List of 16 copies of 2^128 − 1 | 7,807 | 6,586 | 28,748 | 9,539 | 9,793 |

The parser pays a small cost near the tag transition. The 20-digit GCD
result took 18 ns longer to parse and allocated 176 extra Haskell bytes.
Even the seven-digit control allocated 24 extra bytes. Longer inputs
benefit from fewer bank traversals. Writing the 20-digit result fell
from 10,851 to 1,291 Haskell bytes per call. The large gap between chunk
and tight for short wide outputs points to the cost of allocating and
initializing the default buffer. Small differences may reflect timing
noise. These are local measurements and some builds ran concurrently.

## Verification

Both variants passed the arena suite and matched the previous engine
byte for byte on 4,498 [boundary traces](../test/arena/DecimalChecks.hs)
each. The traces include reports, refusals, unread input and emitted
characters.
Tests cover leading zeroes, powers of ten, nested numbers, tag boundaries,
one to sixteen bank words, competing input and scratch limits, and output
budgets one byte short. Every refusal also checked for an empty sink.
All 288 timed CLI batches matched digits stdout. The arena regression
suite now independently checks expected text, errors and unread input
on these cases without building the previous engine.

## Algorithm and bounds

Both [chunk](Decimal-chunk.patch) and [tight](Decimal-tight.patch) apply
independently to the integrated division backend. The code changes only
the boundary and workspace modules.

* Input still reads one character at a time. The first digit that reaches
  the tag bit goes directly through bank A. Subsequent digits accumulate
  in groups of up to nine. A partial group flushes on a delimiter or EOF.
  With factor f at most 10^9, carry is below f, so a multiply-add is below
  2^32 f and can grow the bank by at most one 32-bit digit. If the bank
  has no spare digit, every following character gets an immediate overflow
  check. This preserves the point of refusal even when a byte limit or a
  syntax error follows the overflowing digit.
* Output divides bank A by 10^9. Each intermediate numerator fits in
  62 bits. All groups except the leading one emit exactly nine digits,
  preserving interior and trailing zeroes. For a wide scalar the exact
  length check and rendering share a single conversion. Tuples and lists
  retain the complete preflight and reuse one buffer across their numbers.
* The chunk variant keeps the 20 bytes per configured 64-bit bank word
  buffer. The tight variant uses ten bytes per significant 32-bit digit
  for a standalone wide number. Each digit represents less than 10^10,
  so this fits within the previous bound. With default limits, a 128-bit
  result uses 40 bytes of digit storage instead of 5,120. The scratch banks
  themselves are unchanged.

## Measurement and reproduction

The [runner](run-decimal-study.sh) builds `tight` from production sources.
It reverses the tight patch in temporary directories to recover `base`
and applies the chunk patch to a copy of that baseline for `chunk`.

The [boundary harness](DecimalStudy.hs) reuses a parser and heap, creates
a fresh in-memory character source per parse, and measures writing to a
discarding sink. It checks the complete serialized text separately. Pair
and list writes include clearing traversal marks. Reclamation between
bursts is outside the timed interval. The [raw profile](DecimalStudy.csv)
reports median CPU nanoseconds and cumulative Haskell allocation per
operation over seven samples. The [CLI runs](DecimalCLI.csv) include
startup and I/O, with twelve rounds rotating engine order.

~~~sh
bash experiments/run-decimal-study.sh check
bash experiments/run-decimal-study.sh profile > /tmp/decimal.csv
bash experiments/run-decimal-study.sh cli > /tmp/decimal-cli.csv
~~~
