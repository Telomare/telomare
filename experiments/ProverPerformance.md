# Prover performance

The [integrated patch](prover-performance.patch) roughly halved proof
time on the repository's valid programs. It also removed two avoidable
sources of growth. Branches that feed a later assertion remain expensive.
Production includes all four changes below and a diagnostic fix for
exhaustion of the main proof budget.

## Reproduction

Run from the repository root with GHC, Cabal and patch installed.

    cabal build --offline lib:newlang
    sh experiments/run-prover-performance.sh

The script compiles two temporary copies of the prover and arithmetic
solver. It reverses the branching and performance patches on one copy to reconstruct
the baseline. It compares the elaboration diagnostic or complete proof report
(failures and linear-fuel instance set) for all 55 cases and 5 examples.
It checks the budget diagnostic and runs the independent linear,
completeness and obligation checks on production. The printed temporary
directory contains the CSV files and reports.

[The driver](ProverPerformance.hs) elaborates each program before timing.
It warms up on the same IR, then samples five batches, choosing the batch
size from a pilot run. Each iteration rereads the IR through an IORef and
forces the failure count and linear-fuel set size. Numbers below are
median process CPU milliseconds per proof run and cumulative GHC heap
allocation per run. Allocation includes measurement overhead and is
distinct from peak residency. Timings exclude explicit collections around
batches, parsing, lowering, prediction and execution. GHC 9.12.4, -O1,
one machine. Small timings are sensitive to noise.

| Workload | Baseline ms | Four changes ms | Baseline KiB | Four changes KiB |
|---|---:|---:|---:|---:|
| 26 valid cases and 5 examples together | 38.09 | 17.14 | 274,807 | 126,108 |
| Tree insertion, size and total | 15.36 | 6.13 | 113,811 | 46,078 |
| Map length induction | 0.242 | 0.147 | 1,800 | 1,095 |
| GCD example | 0.166 | 0.070 | 1,294 | 540 |
| 13 output conditions | 114.98 | <0.001 | 931,366 | 5 |
| Same conditions with length assertion | 181.11 | 150.25 | 1,165,541 | 1,038,000 |
| Integer interval, k = 100 | 0.039 | 0.009 | 333 | 94 |
| Integer interval, k = 100,000 | 24.68 | 0.009 | 218,475 | 94 |

The first integration rerun measured 37.57 ms and 17.32 ms respectively
on the 31 valid programs, with the same allocation figures. The script
now compares the baseline with production including the subsequent
[branching improvements](Branching.md). This measured 37.16 ms versus
15.42 ms and 274,807 versus 111,030 KiB.

## What changed in production

1. **Avoid repeated feasibility checks.** To assert equality, submit both
   inequalities together. To decide a comparison, compute the connected
   constraints once. When both alternatives are feasible, record the
   already checked inequality directly in each fork. No intervening world
   mutation occurs. In a separate run, these changes alone reduced the
   valid suite from 36.95 to 25.72 ms and allocation from 274,807 to
   191,599 KiB.
2. **Reuse verification when its premises are unchanged.** The second
   pass normally rechecks functions after identifying instances that
   need caller facts. If that set is empty, its context equals the first
   pass's context. Keep the completed lemmas and all first-pass failures,
   including budget failures. With any caller-dependent instance, keep
   both passes. Before this change the other three improvements together
   took 25.48 ms on the valid suite. This was the largest remaining
   improvement on that workload.
3. **Stop after the last proof-relevant statement in step.** Only the
   prover discards the final main value. Drop a suffix of pure bindings,
   scanning both arms of conditionals. Retain every call, assumption,
   obligation, failure and decrease check, including nested occurrences.
   Do not change the body used for termination checking or lowering.
   This restriction matters for calls eliminated at runtime that still
   need a valid contract.
4. **Prefer a smaller exact interval.** The arithmetic workload excludes
   k/4 through k/2 for ka+(k+1)b on natural a,b. Any positive term is
   already too large. The ordinary projection can leave a wide range of
   slack values to try. When explicit rows prove all involved coordinates
   nonnegative, a row Σ aᵢxᵢ ≤ c with all aᵢ positive bounds each xᵢ by
   floor(c/aᵢ). Try all values of the narrowest such coordinate if that
   takes fewer branches. Here only zero is possible. The explicit sign
   checks are essential after a change of integer coordinates. This
   heuristic preserves completeness and gives no general runtime bound.

Both versions agreed on all fixture reports. Production checks passed
20,000 bounded linear systems, the large integer controls, all 11 valid
targeted obligations, 162 affine induction cases, 20 refinement cases,
357 arithmetic probes and 17,712 interpreted executions. These finite
checks support the changes but do not prove equivalence.

## Remaining bottleneck and a diagnostic fix

For boundary sizes a and b, build a list of n values of the form
`if (a+j)*b then 1 else 0` with j from 1 through n. The prover gives
the different nonlinear products separate symbols. They allow up to
2^n paths even though the test outcomes are correlated. With no further
obligations the main suffix can be discarded. Add the assertion that
the list has spine length n and the same suffix now feeds a proof.
Before the branching improvements, time rose from 0.24 ms at n=5 to 3.17 at 8, 32.25 at 11 and
150.25 at 13. At 15 both variants exhausted the 400,000-statement budget.

On this program the original compiler threw `no position` while reporting
exhaustion. The diagnostic took its location from the first recursive
instance. There were none. The IR now carries the source location of
step directly. The benchmark forces the diagnostic text, so a lazy
exception in its location is visible.

The [branching investigation](Branching.md) tests which values the
prover can ignore, when it can keep alternatives together, and how to
preserve obligations in list heads.
