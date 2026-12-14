# Wide division in the arena

**The arena now uses [base-2^32 division](../arena/Backend/Arena/Workspace.hs).**
In this study it cut elapsed CLI time by 27–58% on the three wide GCD
workloads without increasing scratch space. The digits interpreter still
won on all three.

## Where the time goes

The [earlier profile](ExecutionCentres.csv) attributed 47% of wide GCD
samples to arithmetic. The original input divides exactly, since
2^128 − 1 = (2^64 − 1)(2^64 + 1). The previous binary divider processed
128 dividend bits and subtracted the divisor 64 times. The new divider
computes two base-2^32 quotient digits for that input.

The [prepared measurements](DivisionStudy.csv) use the same dispatcher
for both builds. Each row below gives median CPU microseconds per call,
excluding parsing, serialization and session setup. The divmod rows run
the primitive inside a step returning the full quotient and remainder.

| Workload | Previous arena | Integrated arena | Speedup |
|---|---:|---:|---:|
| Exact divmod, original input | 3.375 | 0.297 | 11.4× |
| 256 bits divided by 37 | 4.116 | 0.276 | 14.9× |
| 256 bits divided by 2^64 − 59 | 3.166 | 0.486 | 6.5× |
| 1024 bits divided by 2^511 + 12345 | 80.019 | 2.212 | 36.2× |
| Original wide GCD | 3.882 | 0.830 | 4.7× |
| Mixed GCD | 25.358 | 10.759 | 2.4× |
| Fibonacci GCD | 158.156 | 55.964 | 2.8× |

The original prepared GCD's Haskell allocation fell from 30,696 to
4,928 bytes per call. Session time fell from 7.75 to 4.76 µs. Roughly
3.93 µs of the latter lies outside prepared execution, based on separate
measurements. For this short case, profile decimal input and output next.
For repeated divisions, investigate loading and saving limb chains and
the subtraction used to determine whether a suffix can be shared.

## End-to-end measurements

[CLI medians](DivisionCLI.csv) in milliseconds per batch over nine
rotating rounds, including compilation of the source program and I/O.
Mixed uses 2^192 − 1234567 and 2^127 + 76543. Fibonacci uses F191 and
F190, which keep Euclid's algorithm running through many remainders.

| Input | Records | Previous arena | Integrated arena | Digits interpreter |
|---|---:|---:|---:|---:|
| 55 and 34 | 12,000 | 32.18 | 32.06 | 31.51 |
| Original wide | 5,000 | 55.08 | 39.98 | 25.17 |
| Mixed | 1,500 | 51.71 | 29.04 | 19.44 |
| Fibonacci | 500 | 87.75 | 36.64 | 16.30 |

The small case bypasses workspace division. Treat its small timing
difference as noise. These are single-machine results.

## Arithmetic and storage

Machine handles zero divisors and smaller dividends before calling
divide. Given A >= B > 0, the divider preserves A and B, writes the
quotient into C and uses D for the shrinking dividend and final remainder.
A single-digit divisor uses Word64 quotRem with the previous remainder
and next digit. Otherwise each window contains a previous remainder
smaller than B followed by one new digit. Consequently the true quotient
digit is below the radix R = 2^32.

Left-shifting the leading digits until the divisor's high bit is set
gives a leading divisor digit v >= R/2. The normalized window fits in
m+1 digits for an m-digit divisor because it is below R times the
normalized divisor. Its top two digits fit in Word64. Only those leading
digits are shifted. No extra workspace digit is stored.

Dividing that prefix by v and capping at R−1 gives an upper estimate.
In units of R^(m−1), the divisor is v plus a fraction below one. For
true quotient digit q the scaled window is below (q+1)(v+1), so dividing
by v gives less than q+1+(q+1)/v <= q+3. At most two add-backs suffice.
The multiply-subtract uses at most (R−1)^2 + (R−1) per product with
carry. The high borrow minus the window's high digit records the debt.
Each add-back decreases the trial digit and any outgoing carry reduces
the debt. The remaining low m digits then hold the new remainder.

## Verification

The [arena regression tests](../test/arena/DivisionChecks.hs) compared both preserved operands
and both outputs against Integer quotRem across 123,158 cases. These
include an estimate needing two add-backs, radix boundaries, full banks
and repeated workspace reuse from 64 to 1024 bits. The new divider passed
the arena suite, including forced collection, scratch exhaustion and
rollback. All 11 profile cases matched the reference results and exact
instruction budgets. Both builds agreed on arena pairs, limbs, session
collections and swept slots. All 108 CLI batches matched digits stdout.

The [runner](run-division-study.sh) builds the production divider (`digit`)
and reconstructs the previous divider (`base`) by reversing the
[integration patch](Division-digit.patch) in a temporary source tree.
Both builds use GHC -O1. Run from the repository root.

~~~sh
bash experiments/run-division-study.sh check
bash experiments/run-division-study.sh profile > /tmp/division.csv
bash experiments/run-division-study.sh cli > /tmp/division-cli.csv
~~~
