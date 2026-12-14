# Admission with a native workspace and core fallback

**Keep separate fuel limits for native prediction and core fallback.**
The [experimental gate](Admission.hs) uses the native workspace first.
When a completed simulation leaves the result storage ambiguous, the
generated core predictor resolves it. A cutoff on either path declines
the step without returning a demand or deciding either program budget.
The CLI, default backend and public session API are unchanged.

## Decision and rollback

The gate runs under the [session lock](../arena/Backend/Arena/Session.hs)
after parsing and counting, before the first step instruction. The
[private build](run-admission-study.sh) counts
dispatch instructions in the live and prediction heaps.

1. Check that the staged address prefix fits. Copy it to the prediction
   heap, preserving sharing. Run [native prediction](../arena/Backend/Arena/Prediction.hs)
   with its own limit on instructions, tree visits and operand scans.
   Exhaustion of fuel, scratch capacity or numeric range ends the attempt.
2. An exact result can proceed with zero core ticks. If the two possible
   [staging allowances](DirectStudy.md) differ, restore the scratch heap
   from the original boundary. Run the portable prediction under a
   separate instruction limit. Require its six fields to match one of
   the two native alternatives. A mismatch invalidates the report.
3. For a completed report, check work and space independently with
   inclusive limits. Check step instructions, cell capacity and bank
   width against the execution profile. An insufficient profile withdraws
   the cumulative storage guarantee. It does not prove execution would fail.
4. A decline uses the session rollback path. It consumes the input
   record and preserves the old state. An admitted step commits only
   after the output callback and acknowledgement succeed.

Both plans remain resident. Before allocating either heap, add the
[session and predictor payloads](AdmissionStudy.md) and reserve any
additional vectors required by the [workspace](PredictionMemory.md).
When a native vector exceeds its core counterpart, reserve its entire
length at eight bytes per slot. Check this estimate against the actual
extra vectors at opening. Snapshot setup can run twice per attempt.
The two fuel counters exclude copying, collector work and host overhead.
Section 15.5 allows interruption. The physical guarantees in section
15.1 still require separate evidence.

## Results

Run from the repository root.

~~~sh
experiments/run-admission-study.sh --hybrid
experiments/run-admission-study.sh
~~~

[The comparison](HybridAdmissionStudy.hs) runs two independent sessions
with 512 live cells, eight execution bank words, 1,024 predictor cells
and 16 predictor bank words. It compares each accepted result with the
interpreter and all six demand fields with core-only admission.

| Successful records | Count | Native fuel | Core instruction ticks |
|---|---:|---:|---:|
| Core only | 168 | — | 824,460 |
| Native with fallback | 168 | 14,061 | 2,736 |

Of the [168 records](HybridAdmissionStudy.csv), 164 completed directly.
Four deliberately ambiguous records required fallback, two projections
and two conditional results. These counts cover one accepted attempt
per record. The two columns use different units and cannot establish
a speedup. Core scratch and compilation costs remain even for records
that never invoke fallback.

The comparison also made 680 deliberate declines. Each record retried
after zero work, one unit below native fuel, one below work and one
below space. Each ambiguous case additionally tried one fewer core tick
and zero ticks with both program budgets zero. Every decline ran zero
step instructions and invoked neither output callback. Every exact-limit
retry committed with the expected instruction count and output.

Separate controls cover opening at the payload limit and one byte below,
parser limits, failed acknowledgement, output refusal, execution profile
shortfalls, snapshot overflow, native capacity and width exhaustion,
huge ordinary addition and a repeat with 10^18 fuel. The original
[192 core-only comparisons](AdmissionStudy.csv) remain the regression
baseline.

## Next investigation

Share the generator's decision about which result description survives
a projection, branch join or repeat. Test whether the native predictor
can select the exact staging allowance on every path without compiling
a second program. Keep the portable report as an independent comparison
until the selection rule has a general justification.

The [terminal staging experiment](TerminalStudy.md) tests this approach
against the original core oracle and measures the cost of opening a session.
