# Declining a step before arena dispatch

**Run the trusted requirements predictor under the session lock, in its
own bounded arena.** Keep three decisions distinct. A completed report
can exceed a program budget, the execution profile can be insufficient
for the cumulative guarantee, or prediction can fail to produce a report.
Only the first establishes that a reported bound exceeds its budget.
None of these proves that actual usage would exceed the budget (§15.5).

[The prototype](Admission.hs) is experimental. Run the
[checks](AdmissionStudy.hs) from the repository root.

~~~sh
experiments/run-admission-study.sh
~~~

The study uses the arena's private typed gate immediately before dispatch.
The script adds diagnostic instruction counters and exposes them to the study.
Production sessions, the CLI and interpreter budgets are unchanged.

## Transaction

1. Generate the [requirements term](ReservationStudy.md) from the
   same step as the execution plan. Never accept a caller-supplied
   predictor as evidence for a different program. Check the combined
   array allowance before opening either mutable heap.
2. Under the existing lock, parse one record and construct exact sizes
   and boundary once. Copy both value arrays through the highest active
   address into the prediction heap. Addresses and sharing survive.
   Reclaim from the copied boundary as sole root, scanning the larger
   of the prior predictor prefix and the new copy. This rebuilds the
   free list and discards old results. No state mirror or second parse
   is needed. An undersized destination declines before copying.
3. Dispatch the predictor with its own cell, bank and instruction limits.
   Only decode a completed six-field report. Check program work and
   space separately using inclusive limits. Also check step instructions,
   sufficient cells and bank width against the live session. These
   comparisons use naturals. The parser has already enforced its limits.
4. On a decline, unwind through the existing rollback path. The record
   has been consumed. No step instruction, sink or finish callback runs.
   The host must retain or resupply the record if retrying. On admission,
   dispatch the original staged boundary. Commit only after output and
   acknowledgement succeed. User exceptions still propagate. Rollback
   cannot undo bytes a sink has accepted.

The input and boundary can fail before the report exists. Output length
is absent from this schema and is checked after dispatch. Neither case
is a prediction refusal. A deliberately tiny output limit exercised
the latter path with nonzero step instructions and no emitted bytes.

## What is bounded

For each plan let F include the shared plan arrays, frames, fuel slots,
bank lengths and machine counters. The configured live session allows
F + 49 C + 52 W + 9 P bytes as in the [reservation study](ReservationStudy.md).
Add the predictor's own F + 25 Cpred + 32 Wpred. Both arenas persist
simultaneously. There is no predictor text parser, output buffer or
size memo. The snapshot uses the predictor's existing value arrays.
Measurements exclude the two diagnostic tick counters. These are array
payloads, excluding GHC overhead, boxed instructions, compilation,
report decoding, callbacks and any buffering of records. The check is
independent of the per-step program space bound.

Predictor instructions include halt. Copying, reset, collection and
arithmetic internals do not consume additional ticks. Consequently an
instruction cutoff is useful for declining prediction but cannot enforce
a wall-clock or total-work bound. The work and space scores remain
experimental under §15.1. Host work can be incurred even on refusal.

## Results

All [192 rows](AdmissionStudy.csv) passed. There are 59 records from
26 fixture programs and five additional records with sharing, sparse
addresses and wide numerals, each at three predictor capacities. Every
row first declines at zero work, then one below the work and space
bounds independently, then one instruction short of prediction. The
last attempt has exactly the reported work, space and required predictor
ticks. All 768 deliberate declines executed zero step instructions and
called neither output callback. All 192 retries matched the interpreter
and the predicted step instruction count.

Separate controls cover the combined array limit and one byte less,
malformed input, a failed acknowledgement, predictor snapshot overflow,
cell exhaustion, scratch exhaustion, insufficient step instructions,
insufficient execution cells and bank width, and output refusal.
A loop with 10^18 fuel was interrupted at 1,000 prediction ticks and
the next records still observed the correct counter state.

The table uses the 59 fixture records only. The live session has 512
cells, eight bank words and 256 parser slots. The predictor has 16
bank words. Each row in the CSV records the first prediction attempt
for that input, before the deliberate retries. All capacities produced
the same report work, space and instruction counts.

| Predictor cells | Median predictor array bytes | Records collecting during prediction | Dispatch collections | Reset work | Dispatch GC work |
|---:|---:|---:|---:|---:|---:|
| 512 | 80,350 | 36 | 565 | 28,943 | 698,198 |
| 1,024 | 93,150 | 19 | 186 | 47,851 | 321,703 |
| 4,096 | 169,950 | 13 | 34 | 117,393 | 163,807 |

Work columns sum [collector units](ManagementStudy.md) over the records.
Reset work excludes the two array copies. The median copied prefix
was one slot and the maximum was 105. The median per-record ratio of
predictor to original instructions was 40.7. This is not a timing ratio.
Predictor instructions ranged from 393 to 129,879. The largest predictor
required 911,854 array bytes even with 1,024 cells, mostly for its plan.

For the next experiment use 1,024 predictor cells with this 512-cell
session. The first additional 12,800 bytes saved 357,587 collector units.
The next 76,800 bytes saved another 88,354. This choice is specific to
the workload. A larger session may have a surviving address above
the predictor capacity even when few cells survive.

Before integration, investigate a cheaper reset that avoids tracing
the previous predictor prefix on every record. Also compare the bounded
core predictor with a directly metered native estimator. Preserve the
distinction between an interrupted prediction and an exceeded bound
regardless of which implementation supplies the report.

The [direct prediction experiment](DirectStudy.md) compares native
metering with the generated core predictor at this session hook.

The [hybrid admission study](HybridAdmissionStudy.md) applies the same
budget and rollback checks to native prediction with bounded core fallback.
