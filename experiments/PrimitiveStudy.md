# Immediate arithmetic in the arena dispatcher

The arena dispatcher now uses [Primitive-strict.patch](Primitive-strict.patch).
It speeds up all six immediate arithmetic loops and leaves the tape and
instruction accounting alone. Keep [branch fusion](FusionAllocation.md)
separate. It adds another 9% on the Fibonacci CLI batch, but duplicates
projection logic and gave back some of the improvement on long GCD chains.

## Where the allocation went

With GHC 9.12.4.20261102 at -O1, the baseline Compute call boxes the
input word and builds an At context. Passing the context fields separately
(args) still boxes the operand and increased allocation on addition.
A separate worker (fast) handles immediate operands and writes the answer
directly. Passing the source slot (slot) lets the worker read the value
itself, saving another 16 bytes per call.

Specializing the division result (lean) lets GHC keep both operands
unboxed across the small worker. A lazy quotient/remainder binding then
costs 88 bytes per division. Matching both fields strictly in a case
(strict) eliminates that cost. See [final STG excerpts](PrimitiveSTG.txt).

Host heap bytes per prepared dispatch, including loop overhead

| Variant | 1,024 additions | 1,024 divisions | Fibonacci 14 |
|---|---:|---:|---:|
| base | 295212 | 360800 | 829496 |
| args | 360748 | 409952 | 932600 |
| fast | 33068 | 33120 | 94920 |
| slot | 16684 | 16736 | 45928 |
| lean | 300 | 90464 | 664 |
| strict | 300 | 352 | 664 |

The final comparison measured 21–30% lower prepared execution time for
the six 1,024-call loops. Fibonacci 14 fell from 378 to 338 microseconds.
Its arena cost stayed at 49,479 instructions and 11,376 pair allocations.
The large change in host heap traffic does not reduce the program's
arena budget.

## Representation and collection

The worker reads both fields before writing the destination. An immediate
input decomposes into zero and its saturating predecessor. Two immediate
fields each fit in 63 bits, so their sum fits in a word. The existing word
constructor promotes large results. Multiplication checks for word overflow
before multiplying and sends overflowing products to the general primitive.
Wide inputs and nonnumeric fields also use the general path.

For zero divisor or dividend smaller than divisor, the result is the
compressed pair (0, dividend), represented by dividend + 1. Otherwise
the quotient is positive and both fields are immediate, so an ordinary
pair is canonical. Allocation uses the original site and loop depth.
Neither immediate field needs a collection root.

## CLI results

Median milliseconds per batch across eight rotated rounds, including
startup and text I/O. Fused combines strict with Fusion-direct.patch.

| Workload | Records | Base | Strict | Fused | Digits interpreter |
|---|---:|---:|---:|---:|---:|
| Fibonacci 14 | 900 | 362.7 | 343.6 | 313.2 | 395.6 |
| GCD | 36000 | 83.0 | 77.1 | 76.5 | 86.0 |
| GCD Fibonacci inputs | 1500 | 74.5 | 73.1 | 75.2 | 41.4 |
| GCD mixed | 4500 | 64.1 | 62.5 | 62.5 | 52.0 |
| GCD wide | 15000 | 81.4 | 81.1 | 81.4 | 68.1 |
| Sum | 9000 | 69.0 | 67.1 | 65.6 | 100.5 |
| Reverse | 6000 | 183.8 | 182.8 | 183.3 | 182.5 |

The earlier lean plus fusion run also improved Fibonacci (345 to 311 ms)
and slowed GCD on Fibonacci inputs (72 to 75 ms). Some builds overlapped
benchmarking. Treat small timing differences as inconclusive. Wide GCD
still warrants investigation before changing the default backend.

## Verification and reproduction

All variants passed the arena suite and matched baseline output on
25,136 session steps, 12,128 budget and capacity cases and 43,740
primitive cases. PrimitiveChecks compares successful values against
primVal and records failures and counters under both collection policies.
The profiles compare instruction and arena counts across 20 rows and
check refusal one instruction short. All 1,022 timed CLI batches matched
the digits interpreter byte for byte.

Run from the repository root. The scripts reverse the strict patch in a
temporary copy before applying each candidate. The first profile and CLI
files are PrimitiveStudy.csv and PrimitiveCLI.csv. The remaining pairs
use PrimitiveLean, PrimitiveStack and PrimitiveStrict with the same
optional CLI suffix.

~~~bash
bash experiments/run-primitive-stg.sh
bash experiments/run-primitive-study.sh sessions
bash experiments/run-primitive-study.sh profile
bash experiments/run-primitive-study.sh cli
bash experiments/run-primitive-study.sh profile lean
PRIMITIVE_SCALE=2 bash experiments/run-primitive-study.sh cli lean
for variant in stack strict; do
  bash experiments/run-primitive-study.sh sessions "$variant"
  bash experiments/run-primitive-study.sh profile "$variant"
  PRIMITIVE_SCALE=3 bash experiments/run-primitive-study.sh cli "$variant"
done
~~~
