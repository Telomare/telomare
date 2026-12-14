# Loading wide integers into arithmetic scratch

**Keep the existing two-pass loader.** The first pass counts links.
The second writes each 64-bit limb directly into its final pair of
32-bit digit slots. Both single-pass alternatives reduced host
allocation but made wide GCD slower. A smaller two-pass modification
removed the same per-limb allocation without a consistent time saving.

## Where the time went

The arena stores the most significant limb first. Arithmetic expects
the least significant digit at index zero. Knowing the length makes it
possible to traverse the chain in order and write the destination backwards.

* [Slide](LoadBank-slide.patch) starts writing at the high end of the
  destination bank. It then moves the digits down, low to high so an
  overlapping copy is safe. An exactly full bank needs no move.
* [Flip](LoadBank-flip.patch) starts at index zero, then exchanges pairs
  of limbs from opposite ends. The low and high digits of each limb
  stay together.
* [Strict](LoadBank-strict.patch) retains both passes and forces the
  link argument even at the end of the copy loop. The [GHC final STG
  excerpts](LoadBankSTG.txt) show the per-iteration Word64 constructor
  disappearing. The link count still allocates an Int per limb.
* [Direct](LoadBank-direct.patch) adds a call to the copy loop directly
  from the end of the count loop. This lets GHC keep the count unboxed
  as well. All current callbacks return a defined final link. The strict
  variants would also force that link for a future lazy callback.

Median nanoseconds to load one 16-limb number, including the harness
call. The two columns for spare capacity show how much the final move
costs even when the shift is only one limb.

| Loader | 16 slots | 17 slots | 256 slots | Host bytes per load |
|---|---:|---:|---:|---:|
| Baseline | 81 | 80 | 81 | 552 |
| Slide | 82 | 150 | 149 | 40 |
| Flip | 144 | 145 | 145 | 40 |
| Strict | 108 | 106 | 105 | 296 |
| Direct | 99 | 98 | 98 | 40 |

The [first measurement](LoadBankStudy.csv) and [repeat](LoadBankRepeat.csv)
cover 1 through 128 limbs. With 256 slots the repeat measured 83 ns
for base, 151 for slide, 144 for flip, 102 for strict and 96 for direct.
Measured host allocation was 40 + 32 bytes per limb for base, 40 + 16
bytes per limb for strict, and a flat 40 bytes for the other builds.
These figures include the fixed measurement overhead. Some isolated
measurements overlapped other builds. The CLI trials ran separately.

## End-to-end comparison

Median microseconds per record, including startup and I/O, across ten
rotated batches per build in the [GCD repeat](LoadBankGCDRepeatSummary.csv).

| Bits | Base | Slide | Flip | Strict | Direct |
|---:|---:|---:|---:|---:|---:|
| 60 | 5.84 | 5.90 | 5.85 | 5.90 | 5.85 |
| 128 | 19.53 | 20.20 | 19.87 | 20.02 | 19.47 |
| 256 | 49.83 | 52.16 | 51.29 | 51.40 | 49.82 |
| 512 | 135.54 | 143.74 | 141.89 | 138.86 | 134.08 |
| 1,024 | 395.12 | 429.79 | 424.33 | 406.27 | 392.77 |

On 1,024-bit GCD, slide took 8.9% longer in the [first trial](LoadBankGCDSummary.csv)
and 8.8% longer in the repeat. Flip took 7.7% and 7.4% longer.
Direct went from 1.45% slower to 0.60% faster. On [list sums](LoadBankSumSummary.csv)
direct was within 1% of base at every width. The allocation reduction
alone does not justify a speed claim.

## Failure and verification

All four candidates passed the arena suite and matched the integrated
baseline on 147,614 comparison rows apiece. All 700 timed CLI batches
matched Python's independent GCD or sum output. The [load harness](LoadBankStudy.hs)
checks a full decimal round trip after each timing series.

A separate [scratch probe](LoadBankChecks.hs) preloads 7 into a one-limb
bank, attempts to write two limbs, inspects the old bank and retries
with 9. Every build reported ScratchExhausted and succeeded on retry.
The [internal contents](LoadBankScratch.csv) changed to 102 in slide and
flip, the first limb written before the overflow check on the second.
The baseline and both two-pass candidates still held 7. The failed
operation produced no program result. This distinction matters to any
caller expecting a failed load to leave scratch unchanged.

## Reproduction

The [driver](LoadBank.py) uses the existing GCD and sum streams. The
[first GCD trial](LoadBankGCD.csv) uses seeds 3 and 4, the [repeat](LoadBankGCDRepeat.csv)
uses 5 and 6 and adds a 60-bit control, and [sums](LoadBankSum.csv)
use seeds 3 and 4. Each engine occupies every position once per seed.
We used GHC 9.12.4.20261102 at -O1. The generated worker names in the
STG excerpts can vary with the compiler.

Run from the repository root with GHC, patch and Python 3.10 or newer.
Set PYTHON if needed. Omit LOAD_CPU for default affinity. The optional
directory retains the CSVs and compiler excerpts.

~~~sh
LOAD_CPU=3 bash experiments/run-load-bank.sh /tmp/load-bank-results
~~~

The next experiment I recommend is to measure how often consecutive
arithmetic operations reuse a wide operand already in scratch. Count
only opportunities where the bank is unmodified and no collection
could have recycled the operand's address. That measures the potential
to avoid both passes before adding cache state or invalidation logic.

[The follow-up study](Reuse.md) measures reuse across consecutive wide
divisions and compares copying the digits with rotating the banks.
