# Wide GCD after immediate arithmetic integration

The [combined prototype](WideGCD-unit.patch) is the strongest candidate
for Fibonacci inputs in this initial study. See the
[varied stream benchmarks](WideStreams.md) before
integrating it. It consistently helped consecutive Fibonacci inputs, where
nearly every wide division takes the shortcut. The two other wide GCD
batches showed little change.

## Cost and alternatives

The [instrumented baseline](WideGCDCentres.csv) spent 29.1% of sampled
Fibonacci GCD time in dispatch, 16.2% in wide predecessor, 13.5% installing
cells, 9.8% dividing and 13.5% loading and saving arithmetic banks. The
profiler changes code generation. Use those shares to select experiments
and the uninstrumented comparisons below to assess the results.

* [Numeric](WideGCD-numeric.patch) handles numeric operands directly,
  avoiding general spine processing. It keeps both scratch loads before
  comparison and saves the remainder before the protected quotient.
* [Guard](WideGCD-guard.patch) keeps the general path and substitutes a
  subtraction when the quotient is provably one and the dividend has no
  ordinary prefix to preserve.
* [Unit](WideGCD-unit.patch) combines numeric dispatch and the shortcut.
  A zero divisor or an ordinary tree still goes through existing logic.

For A ≥ B > 0 with equal digit counts, let a and b be the leading
base-2³² digits and S their place value. If a < 2b then
A < (a+1)S ≤ 2bS ≤ 2B. Thus the quotient is one. The comparison fits
in Word64. If the test fails we still divide. Subtracting in bank A
is safe here because the original dividend is no longer needed for
suffix sharing. The shortcut uses the same remainder allocation and
the same immediate quotient as the full operation.

[Replaying Euclid](WideQuotients.csv) certified 90 of 99 positive wide
divisions on Fibonacci inputs, 4 of 12 on mixed inputs and 0 of 1 on
the exact wide division. On 1,000 deterministic pairs at each of 128,
256 and 512 bits the test certified about 40% of positive wide divisions.
These counts measure applicability only.

## Measurements

Prepared Fibonacci GCD, median CPU time and host allocation per dispatch

| Comparison | Variant | Microseconds | Bytes |
|---|---|---:|---:|
| First | Integrated baseline | 38.15 | 165067 |
| First | Numeric | 37.13 | 150795 |
| First | Unit | 34.41 | 117227 |
| Second | Integrated baseline | 38.35 | 165067 |
| Second | Guard | 35.94 | 131499 |
| Second | Unit | 34.86 | 117227 |

All variants used 2,478 instructions, 757 pairs and 766 limbs. See the
[first](WideGCD.csv) and [second](WideGCDGuard.csv) prepared runs.

CLI milliseconds per batch, median of eight rotated rounds

| Batch | Base | Numeric | Unit | Digits |
|---|---:|---:|---:|---:|
| Small GCD | 75.48 | 75.45 | 75.12 | 85.75 |
| Wide GCD | 79.53 | 79.29 | 79.97 | 67.10 |
| Mixed GCD | 61.08 | 61.57 | 60.77 | 50.64 |
| Fibonacci GCD | 72.18 | 69.08 | 67.12 | 40.11 |

The [second run](WideGCDGuardCLI.csv) repeated the [first run](WideGCDCLI.csv)
with guard replacing numeric. Fibonacci GCD took 73.54 ms on base, 70.22
on guard, 67.69 on unit and 40.76 on digits. Some compilation overlapped
measurements. Small differences on the other inputs are inconclusive.

## Checks and reproduction

Every variant passed the arena suite and matched the baseline on 25,136
session steps, 12,128 budget cases, 43,740 primitive cases and 32,640
limb cases, including failure counters. Each prepared run checked results,
instruction limits and arena counts. All 448 CLI batches matched digits
output. The experimental patches apply independently to temporary copies.

~~~sh
cabal build --offline exe:newlang
bash experiments/run-limb-centres.sh
runghc experiments/WideQuotients.hs
for mode in profile sessions cli; do
  bash experiments/run-wide-gcd.sh "$mode"
  bash experiments/run-wide-gcd.sh "$mode" guard
done
~~~
