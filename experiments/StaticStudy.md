# Static collection estimates for the flat dispatcher

The [analysis](StaticGC.hs) derives allocation and survivor bounds before
dispatch. Its inputs are the lowered SSA graph, capacity C, scratch width
W in 64-bit words per bank, initial occupancy ceiling U and enforced
instruction limit I. U includes pinned state and garbage. The experiment
reads occupancy after loading and before dispatch. Earlier admission would
need a bound on staging occupancy too.

**Keep this as an experimental fallback.** On the eight generated
predictors it cuts the coarse allocation ceiling by a factor of 13 to 16.
Even then the smallest allocation bound exceeds 64 million cells, and
every live bound reaches capacity. For example, reference Fibonacci
actually attempted 341,544 allocations and collected 1,053 times. The
static bound allows 69,179,935 collections.

## Results

[Recorded data](StaticStudy.csv) use 512 cells and four words per bank.
The predictor limit is two million instructions. The original fallback
allows 1,024,000,000 attempts on every predictor. The middle columns
separate the effect of analyzing paths from that of tracking operands.

| Program | Model | Paths alone | With operands | Actual attempts | Peak survivors |
|---|---|---:|---:|---:|---:|
| reverse 64 | reference | 93,438,162 | 64,000,780 | 35,457 | 294 |
| reverse 64 | digits | 96,555,337 | 64,000,780 | 34,146 | 294 |
| sum 32 | reference | 94,875,656 | 64,844,526 | 168,968 | 347 |
| sum 32 | digits | 97,883,456 | 65,461,711 | 62,762 | 348 |
| gcd 8 | reference | 95,750,653 | 74,836,674 | 51,078 | 346 |
| gcd 8 | digits | 97,274,084 | 76,594,479 | 6,104 | 207 |
| fib 7 | reference | 95,750,653 | 69,180,446 | 341,544 | 306 |
| fib 7 | digits | 97,883,456 | 65,461,711 | 97,667 | 308 |

Two controls use 10,000 instructions. The temporary-pair loop from the
[pause study](PauseStudy.md) gets a 30-cell survivor bound, including
initial occupancy. It collected twice against a bound of 82. A loop that
adds a pair to its state each iteration falls back to 512. It retained
399 cells just before its last allocation.

## Bounding every execution prefix

For each simple instruction charge its maximum number of cell allocation
attempts, including any failed attempt. Constants, left projections and
comparisons cost zero. A right projection, constructor, saturated
subtraction or fuel decrement can save one bank. Multiplication can save
two banks. Division with remainder can save two banks and a pair. When
the quotient is zero, the implementation can instead construct a successor
from an existing remainder. Each arena word covers two 32-bit scratch
digits.

Addition to an ordinary pair can prepend up to C cells. The dispatcher
rejects a longer prefix before allocating. If the first operand is known
numeric, W suffices. A known second operand k limits the prefix to
min(C,k). The forward analysis tracks zero, literal successors, numeric
results and fields of constructed pairs. Loop parameters and joins start
unknown. It uses no runtime operand values.

For a trial rate r in units of 1/256 cell per instruction, assign each
instruction weight 256 times its charge minus r. Summarize each block by
the greatest complete weight and greatest prefix weight including the
empty prefix. Sequence adds complete weights and takes the larger of the
first prefix and the first complete weight plus the second prefix. Choice
takes componentwise maxima and includes the test and move. Repeat charges
entry once and includes the back edge in each iteration. A positive
complete iteration rejects the rate. Otherwise repetitions can only
reduce the weight before the final partial iteration. Zero iterations
are possible. Omitting the terminal halt is conservative.

Binary search finds the smallest accepted integer rate. If the largest
prefix weight is B, every execution of at most I instructions attempts
at most floor((r I + B) / 256) allocations. The analysis also takes the
minimum with I times max(C,2W+1). An interrupted operation receives its
full instruction charge. Rate and prefix computations use unbounded
integers.

## Bounding survivors

The analysis counts newly allocated cells reachable from each SSA value.
It adds U once for all inherited cells. It sums bounds over the logical
root maps before slot reuse, saved fuels and the current instruction's
entire allocation allowance. This covers temporary protected operands
and partially built chains. Shared descendants may be counted repeatedly.

A loop tries the larger of its initial state's fresh reach and 2W as
an invariant. Its saved fuel can retain the initial fuel or a replacement
chain of at most W words. The back edge also protects the next state and
allows W new words for a decrement. If the body can exceed the candidate,
the analysis discards the speculative live estimate and allows the whole
arena. Initial occupancy plus all attempts supplies another ceiling.
These estimates feed the [OnFull rule](CollectionBound.hs). They cover
dispatch collector work in structural units. They give no physical
latency guarantee or assurance that execution finishes within I.

## Verification and next step

Run `sh experiments/run-static-study.sh > static.csv` at the project root.
[The driver](StaticStudy.hs) checks 4,256 pairs of dispatches under
EveryAllocation and OnFull, including short instruction limits, exhausted
arenas, nested repeats, prefix addition and multi-limb arithmetic. A
product followed by addition caught an early mismatch between scratch
digits and arena words. This case remains in the suite. EveryAllocation
counts attempts including failures and measures peak survivors. OnFull
checks pass counts and total structural work. Neither measurement supplies
the static estimates.

The next experiment should track loop state field by field. Start with
the transfer of list cells between an input suffix and an accumulator,
and retain numeric facts across iterations. Check how often this proves
spare capacity at collection sites on these same programs. The gap
between the profile and static results is too large for admission control.
No production backend, cost model or default changed.
