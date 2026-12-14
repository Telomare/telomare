# Where the 32 bytes went

**The allocation came from returning the projected value through the
VM's error-handling code.** Both new prototypes remove the overhead on
all 14 prepared benchmark rows. The speed benefit is concentrated in
Fibonacci. The production dispatcher is unchanged.

## Identifying the objects

I compiled the [original branch experiment](Fusion-branch.patch) with
GHC 9.12.4.20261102 at -O1, without profiling. The [final STG and Cmm
extract](FusionSTG.txt) shows the same sequence on the ordinary-pair
paths of TestLeft and TestRight. The projection reads a raw 64-bit
payload from the arena. At the point where the possible paths meet,
GHC constructs a boxed Word64 and a Right referring to that box. The
consumer immediately examines the result and uses the word to update
the frame and select the next instruction.

The Cmm writes the Word64 header and payload at Hp−24 and Hp−16,
then the Right header and pointer at Hp−8 and Hp. These four eight-byte
writes account for 32 bytes. This explanation applies to the ordinary
pair paths. Some other inputs use a shared zero or the separate
wide-number decrement.

This predicts the measured excess exactly on two independent programs.
Reverse 64 executes 65 left tests, giving 2,080 bytes. Fibonacci GCD
executes 191 right tests, giving 6,112 bytes. The [trace counts](FusionCombinedTrace.csv)
are for these same projection-and-test sites.

## Two experiments

[Direct](Fusion-direct.patch) passes the projected value straight to a
local function that writes the frame and branches. Each successful
projection calls that function inside its own path. GHC can now pass
the raw value to the shared code. The existing wide decrement still
propagates failure. A budget of one permits the projection and its write,
then refuses the following test.

[CPS](Fusion-cps.patch) extends this technique to the combined fusion
experiment. The pair constructor and tail operation take a function
that consumes the result. Existing callers use pure for that function.
The fused paths supply the frame write or the write and branch. This
keeps the arithmetic, allocation and error paths shared. Each original
allocation site is preserved and the second constructor reads its
operands after the first write. The second tape slot remains addressable.

Neither prototype changes the arena representation, the instruction
count, or GHC options. All the allocation figures below describe
cumulative Haskell heap traffic per prepared call.

| Workload | Production | Original branch | Direct | CPS |
|---|---:|---:|---:|---:|
| Reverse 64 | 258 | 2,338 | 258 | 258 |
| Sum 16 | 5,854 | 8,030 | 5,854 | 5,854 |
| Fibonacci GCD | 196,747 | 202,859 | 196,747 | 196,747 |
| Fibonacci 14 | 829,496 | 966,008 | 829,496 | 829,496 |

The [first comparison](FusionDirect.csv) checks the original branch
patch against direct. The [second comparison](FusionCPS.csv) repeats
direct alongside CPS. Both use the same prepared CPU timing harness.
The original combined experiment allocated 1,122,808 bytes on Fibonacci
14. CPS reduces that by 293,312 bytes.

## Execution time

Median prepared CPU microseconds per call in the second comparison.

| Workload | Production | Direct | CPS |
|---|---:|---:|---:|
| Reverse 64 | 5.10 | 5.00 | 4.99 |
| Sum 16 | 4.06 | 3.85 | 3.85 |
| Fibonacci 14 | 375.08 | 349.75 | 348.88 |
| Fibonacci GCD | 40.45 | 40.22 | 40.49 |
| Immediate back edges | 15.55 | 15.90 | 15.75 |
| Three-limb fuel | 8.70 | 8.72 | 9.02 |

The [first CLI run](FusionDirectCLI.csv) measured 125.16 ms for
Fibonacci 14 in production and 117.51 ms with direct. The [second
run](FusionCPSCLI.csv) measured 126.08 and 117.97 ms respectively.
CPS took 119.69 ms and fell behind direct on six of seven CLI medians.
Some builds ran concurrently. Treat small differences cautiously.

## Larger batches and decision

The [third CLI run](FusionLongCLI.csv) tripled the records per batch
to reduce the influence of startup. The table gives median elapsed
milliseconds over eight rounds with rotating engine order.

| Workload | Records | Production | Direct | CPS | Digits |
|---|---:|---:|---:|---:|---:|
| Fibonacci 14 | 900 | 360.03 | 338.15 | 333.61 | 397.97 |
| Reverse 64 | 6,000 | 190.43 | 185.13 | 182.41 | 183.49 |
| Sum 16 | 9,000 | 67.48 | 66.20 | 65.72 | 100.39 |
| Small GCD | 36,000 | 81.32 | 80.99 | 81.99 | 84.68 |
| Wide GCD | 15,000 | 82.99 | 81.84 | 82.08 | 68.42 |
| Mixed GCD | 4,500 | 64.05 | 63.58 | 63.58 | 51.01 |
| Fibonacci GCD | 1,500 | 73.71 | 75.82 | 74.44 | 40.38 |

**Direct is the better candidate if adopting fusion.** Its Fibonacci 14
gain held near 6% in all three comparisons. The broader CPS version
added complexity without a repeatable advantage. I would keep production
unchanged for now. Reverse changed direction across runs and Fibonacci
GCD was slower with direct in all three. The direct patch also duplicates
the right projection logic, which should be shared before integration.

[PrimitiveStudy.md](PrimitiveStudy.md) follows up on primitive dispatch. In the baseline STG, Compute
constructs an At context and a boxed Word64 before calling primitive.
Measure whether passing the site, depth and argument separately can
delay those allocations until a collection or an actual cell write.

## Verification and reproduction

Both new builds passed the arena suite and matched the integrated
engine on 12,128 budget and capacity cases and 25,136 full session
records each. The prepared harness compared instruction counts, cell
counts, collections and sweep counts, tested exact and one-short budgets
and verified results. All 672 timed CLI batches matched digits output.

~~~sh
bash experiments/run-fusion-stg.sh
bash experiments/run-fusion-study.sh profile direct
bash experiments/run-fusion-study.sh cli direct
bash experiments/run-fusion-study.sh sessions cps
bash experiments/run-fusion-study.sh profile cps
bash experiments/run-fusion-study.sh cli cps
FUSION_SCALE=3 bash experiments/run-fusion-study.sh cli cps
~~~
