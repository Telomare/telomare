# Repeated wide arithmetic and loop fuel

**The arena uses the [compact implementation](Limb-compact.patch).**
The mixed and Fibonacci GCD batches took 14% and 17% less time in the
original study. The digits interpreter still leads on both. The
interpreter remains the default.

## Where the transfers come from

The [profile](LimbCentres.csv) covers 3,000 records per input on the
integrated decimal backend. For consecutive Fibonacci inputs F191 and F190,
the arithmetic primitives loaded 198 banks and saved 198 per record.
Another 190 loads and 190 saves came from the dispatcher. Each successful
loop back edge decrements a wide fuel value even as the Euclidean operands
shrink to immediates. On the mixed case the dispatcher made 47 transfers
in each direction, compared with 24 each for arithmetic primitives.

| Fibonacci GCD phase | Share of classified ticks |
|---|---:|
| Dispatch excluding named operations | 23.23% |
| Bank loads and saves under dispatch | 18.00% |
| Cell installation | 13.35% |
| Bank loads and saves under arithmetic | 11.01% |
| Division | 7.55% |
| Subtraction | 3.62% |

The [classifier](LimbCentres.jq) assigns each sample to the nearest named
operation. Installation has its own row even when called from a save.
Profiling changes compiler optimization decisions. The timings below
come from separate uninstrumented GHC -O1 builds.

## Experiments

Each patch applies independently to the previous arena. The runner
builds compact directly from production and reconstructs the baseline
by reversing the compact patch in a temporary directory.

1. [Inline](Limb-inline.patch) lets GHC specialize the workspace load,
   save and small-value checks at their call sites. The traversal and
   allocation callbacks can then inline into their loops.
2. [Skip](Limb-skip.patch) also skips incrementing by zero. For divmod
   with A >= B > 0, the amount dropped from A is a positive multiple
   of B. With no ordinary prefix there is no suffix to share, so save
   the remainder directly. Mixed spines keep the original subtraction
   and suffix test. The quotient and its allocation are unchanged.
3. [Fused](Limb-fused.patch) adds a specialized predecessor to the wide
   tail operation. Read the big-endian payloads into bank A in traversal
   order, then walk backwards and propagate a borrow while emitting the
   new chain. This removes the counting pass and separate decrement pass.
4. [Compact](Limb-compact.patch) isolates that predecessor behind a
   non-inlined helper. This keeps the larger loop out of the inlined
   pair and immediate paths. The ordinary loop's Haskell allocation
   returned to 248 bytes from 29,728 in the fused build. The compact
   executable was 4,020,288 bytes, up 0.21% from 4,011,984.

The predecessor uses the same two 32-bit scratch digits per input limb.
It checks capacity before allocating any output. Scratch contains only
payloads. The existing allocator protects the partial chain during
collection and emits cells low end first. A leading zero disappears only
after a borrow through all lower limbs, which then contain all ones.
A single limb crossing below 2^63 becomes an immediate.

## Prepared execution

[Median CPU microseconds per call](LimbStudy.csv), excluding parsing and
serialization. The [loop controls](LimbStudy.hs) have an independent
countdown, 190 decrements and 389 instructions each. They preserve the
starting state for subsequent session calls.

| Workload | Base | Inline | Skip | Fused | Compact |
|---|---:|---:|---:|---:|---:|
| Small GCD | 1.00 | 0.99 | 0.99 | 1.29 | 0.99 |
| Wide GCD | 0.81 | 0.72 | 0.69 | 0.76 | 0.68 |
| Mixed GCD | 10.52 | 9.95 | 9.44 | 9.95 | 8.53 |
| Fibonacci GCD | 54.82 | 51.26 | 47.07 | 48.28 | 43.05 |
| Immediate fuel | 2.24 | 2.21 | 2.25 | 3.29 | 2.23 |
| Three limbs | 16.52 | 14.73 | 14.87 | 10.25 | 9.95 |
| Sixteen limbs | 62.44 | 52.53 | 52.24 | 38.22 | 41.34 |

Prepared Fibonacci GCD allocated 196,747 Haskell bytes per call with
compact, down 42% from 341,635. Arena allocations remained 757 pairs
and 766 limbs. The compact implementation wins on the combined workload
even though fused was faster on the isolated sixteen-limb loop.

## CLI results

Median elapsed milliseconds per batch in the [eight-round comparison](LimbCompactCLI.csv).
Engine order rotates. The [first ten-round experiment](LimbCLI.csv)
compared base, inline, skip, fused and the interpreter. It exposed the
small GCD regression with fused, from 32.84 to 37.21 ms.

| Workload | Records | Base | Skip | Compact | Digits interpreter |
|---|---:|---:|---:|---:|---:|
| Small GCD | 12,000 | 33.02 | 33.45 | 33.47 | 32.60 |
| Wide GCD | 5,000 | 31.96 | 30.30 | 30.83 | 24.62 |
| Mixed GCD | 1,500 | 30.15 | 27.27 | 25.92 | 19.18 |
| Fibonacci GCD | 500 | 37.46 | 33.90 | 31.12 | 16.25 |

These local runs overlapped with some builds. Treat small differences
such as the 1.4% increase on small GCD cautiously. After integration,
profile the remaining dispatch and allocation work. Fibonacci GCD
still takes about 1.9 times as long as the digits interpreter.

## Verification and reproduction

All four candidates passed the arena suite and matched the baseline
on 32,640 [differential cases](LimbChecks.hs) each, including failures,
complete statistics and fuel depth. The cases exercise borrow chains,
tag boundaries, small cell capacities, insufficient scratch, ordinary
prefixes and forced collection. Successful outputs also matched digits.
The prepared harness checks full results and exact instruction limits.
Instruction counts, pair and limb counts, session collections and swept
slots matched across all 14 workloads. All 328 CLI batches matched digits
stdout. In the [broader controls](LimbControls.csv) prepared Haskell
allocation was identical outside wide GCD, including Fibonacci 14,
reverse, sum, immediate back edges and pair construction.

Run from the repository root with GHC, Cabal, profiling libraries and jq.
The second profile command repeats base and skip alongside compact.
The stored table includes those first two variants only once.

~~~sh
cabal build --offline exe:newlang
bash experiments/run-limb-centres.sh baseline
bash experiments/run-limb-study.sh check
bash experiments/run-limb-study.sh check compact
bash experiments/run-limb-study.sh profile
bash experiments/run-limb-study.sh profile compact
bash experiments/run-limb-study.sh controls
bash experiments/run-limb-study.sh cli
bash experiments/run-limb-study.sh cli compact
~~~
