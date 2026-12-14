# How often should the predictor count surviving cells?

**A check every 17 single-cell allocations was a good compromise in
512 cells.** The predictor still admitted all 13 workloads. Among the
nine that needed more than the cumulative check, the extra prediction
pass took 213 ms in aggregate, down from 1.81 s for Trace and 564 ms
for Sum. Sum alone could only admit one of those nine. The combined
dispatch collection work bound grew 10.6% relative to Trace.

At 65,536 cells I would allow 32 additional cells between checks.
All four workloads needing the second check kept the same collection
count bounds as Trace. The sum of their work bounds grew by 0.13%.
The extra pass took 127 ms compared with 439 ms for Sum and 1.37 s
for Trace. These results change the [previous recommendation](SurvivorStudy.md).
For the Haskell prototype, keep the cumulative test first and go
directly to occasional tracing if that test cannot establish fit.
Reserve full Trace for cases where collection work is near a budget.

## Measurements

Each row below covers the same nine workloads at 512 cells. The
[deterministic table](WindowStudy.csv) also includes the four source
steps where cumulative allocation already sufficed. An allowance counts
cell allocation attempts. One instruction can consume multiple cells.

| Allowance | Root checks | Graph walks | Pass bound | Work bound | CPU for survivor pass |
|---|---:|---:|---:|---:|---:|
| 0 (Trace) | 897,726 | 789,571 | 4,370 | 7,024,464 | 1,810 ms |
| 8 | 99,752 | 87,777 | 4,515 | 7,347,344 | 304 ms |
| 16 | 52,812 | 46,491 | 4,703 | 7,766,172 | 213 ms |
| 32 | 27,207 | 23,951 | 5,149 | 8,758,815 | 163 ms |
| All remaining room | 2,871 | 2,675 | 893,329 | 1,971,426,807 | — |

**Leaving just one cell free was a poor time policy.** It establishes
space for the next allocation, but the [collection rule](PauseStudy.md)
must then allow another collection on every subsequent attempt. For
example, the temporary-pair control collected 195 times in 512 cells.
The unrestricted allowance permitted 99,491 passes. A 16-cell allowance
permitted 201. These options change prediction only. Actual collection
work across the nine workloads stayed at 3,504,656 structural units.

[Timing data](WindowTiming.csv) uses the median CPU time of five warmed
batches on prepared graphs. The totals sum one per-call median per
workload. The 512-cell series uses allowances 8, 16 and 32. The default
capacity series times 32. Each comparison includes the logical
survivor interpretation, excluding compilation, cumulative prediction,
host staging and actual execution. Cumulative GHC allocation on the
nine workloads fell from 12.2 GB for Trace to 1.51 GB at 16. This
still leaves substantial prediction overhead. These machine-specific
measurements do not bound peak memory or end-to-end latency.

## Rule and assumptions

[Window](SurvivorPrediction.hs) uses the same slot maps, pinned roots,
active fuels and temporary result protection as Trace. For capacity C
and allowance W, start with no credit. At an instruction with a positive
allocation bound a, choose one of two paths.

1. If a fits the remaining credit, increment the current survivor bound
   by a and subtract a from the credit. Skip reading the slot map.
2. Otherwise check the roots. Include the pinned state, its annotation
   and up to a − 1 cells built earlier in the instruction. With the
   resulting bound B, set credit to min(W, C − 1 − B), saturating at zero.

The reported peak is the maximum across **both** paths. A checked
instruction covers all its partial allocations up to the final attempt.
At most one further cell from it can be live after that attempt. The
next allocating instruction can add at most a − 1 more before its own
final attempt. This explains the increment by a. Intervening operations
can only move, project or release existing references. The argument
relies on complete entry maps, including references needed later by
continuations, and no resurrection of a dead reference. It must be
revisited if the machine gains new host roots during dispatch.

A skipped check cannot raise the bound above C − 1. When Trace would
certify fit, recalculating the same roots also fits. Host staging and
the independent cumulative alternative still apply. Recompute the rule
for the chosen capacity. A smaller allowance can tighten the time
bound without changing execution.

### Preventing accumulated error

An initial version reused the cheap root sum whenever it was below
the previous peak and then granted a fresh allowance. Because that peak
already included slack, repeated reuse could inflate it again. On the
digits sum predictor at 512 cells with W = 32, the estimate grew from
348 with Trace to 500, allowing 5,191 collections.

The revised check accepts the cheap sum only when the sum, other
charges and the **entire next allowance** already fit under the prior
peak, or when the roots contain zero graph cells. Otherwise it traces
the shared descriptions. Each interval therefore either stays under
the previous peak or starts from a traced bound and adds at most W.
The resulting peak is at most the Trace peak plus W. The same sum case
now gives 376 cells and 458 passes, with 226 actual passes.

## Verification and limits

The [driver](WindowStudy.hs) checks each estimate against forced
collection before every allocation, OnFull pass counts and structural
work. It checks the result and total attempts against the cumulative
predictor, and the maximum permitted slack against Trace. Seeded
sessions must complete at each tested positive capacity chosen for
admission. The 5,361 stress cases cover tight and roomier configurations
under the same inputs as the survivor study. Twelve growing-list controls
also test both sides of a real capacity failure. A result that needs
n + 1 cells must be declined at n cells and admitted at n + 1.

This experiment keeps the earlier scratch, instruction and staging
rules. It supplies no portable implementation of mutable graph marks,
no physical conversion constants and no production admission policy.
The [root-sum follow-up](SumWindowStudy.md) applies the same spacing
rule without identity marks. It tests the accounting update in portable
core and compares the two approaches across seven arena capacities.

~~~sh
sh experiments/run-window-study.sh > /tmp/window.csv
diff -u experiments/WindowStudy.csv /tmp/window.csv
sh experiments/run-window-study.sh timing > /tmp/window-timing.csv
sh experiments/run-survivor-study.sh > /tmp/survivors.csv
diff -u experiments/SurvivorStudy.csv /tmp/survivors.csv
~~~
