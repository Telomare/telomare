# Value lifetimes in structured graphs

**Use last-use allocation for the next backend prototype.** Keep the live
sets available to the memory manager. Reusing a slot helps with memory
pressure, but the previous value remains a GC root until it is overwritten
or excluded from scanning. The experiment found a concrete case where
that distinction mattered.

## Frame size and CPU

The [previous graph layout](GraphStudy.md) reused slots between sibling
blocks and reserved all prior parent bindings. The new layout reserves
only values needed later, including captures across loop iterations.
These are physical slots holding references to values.

| Workload | Step slots | Reference predictor slots | Digits predictor slots |
|---|---:|---:|---:|
| Reverse 64 | 15 → 6 | 1,474 → 89 | 1,474 → 89 |
| Sum 32 | 26 → 6 | 3,188 → 135 | 2,722 → 129 |
| GCD, index 8 | 18 → 5 | 3,808 → 222 | 1,985 → 110 |
| Fibonacci 7 | 31 → 8 | 4,152 → 163 | 3,428 → 146 |

The eight predictor frames shrank by 94–96%. Warm CPU fell by about
3–12% with reuse alone. Ordinary step times were within about 1% of
the previous layout in this run. Cumulative allocation barely moved for
large predictors. Reference Fibonacci saved about 32 KB in a call that
allocated 33 MB. The frame is allocated once per call, while intermediate
values can be allocated on every iteration.

We tested three policies on the same slot assignment.

* **reuse** lets a dead reference stay until the slot is overwritten.
* **edges** writes zero at branch and loop boundaries to release discarded
  inputs and scratch results. It can still leave stale temporaries inside
  straight-line code.
* **clear** also writes zero after simple instructions when a final
  operand's slot is neither reserved nor immediately reused for the result.

Compared with reuse, edges added 12–27% CPU and clear added 12–33% across
the eight predictors. Each zero write is an interpreted instruction.
These figures depend on the execution engine. Some writes are redundant,
particularly on paths that immediately overwrite the same slot.

## Does a smaller frame reduce live heap?

[Sampled high-water marks](LifetimeHeap.csv) in decimal MB, one process per
cell. Each test starts with a compressed numeral of size 100,000. A round
trip builds an ordinary spine of zeros ending in (1,0) using add, then
multiplies its spine length by one to obtain a compressed numeral again.

| Stress case | Packed | Reuse | Edges | Clear |
|---|---:|---:|---:|---:|
| Twelve consecutive round trips | 19.26 | 2.46 | 2.46 | 2.46 |
| Large condition in a high slot | 3.91 | 3.92 | 2.46 | 2.46 |
| Optional round trip taken, then another | 2.86 | 2.07 | 2.07 | 2.07 |
| Optional round trip skipped, then another | 1.73 | 1.76 | 1.76 | 1.76 |
| Million units of fuel, immediate stop, then another trip | 2.87 | 2.11 | 2.11 | 2.11 |
| Twelve iterations of one loop | 4.44 | 2.46 | 2.46 | 2.46 |

In the second row, pending additions keep low slots occupied while a
conditional tests a large spine. The selected arm returns the original
numeral. The additions then finish and a second expansion uses low slots.
The old condition survives in a high slot if the collector scans the whole
frame. Clearing it at arm entry cut the sampled peak by 37%. All three
new layouts had exactly 13 slots in this case.

The RTS records the maximum live Haskell heap observed at collections.
This includes the program and setup, can miss short peaks and excludes
other process memory. The tests use one generation and a 256 KiB nursery.
The numbers illustrate retention under stress. They provide no bound on
backend memory, and the reduction on the chain should not be extrapolated
to ordinary predictor workloads.

## Allocation rules

[Graph.hs](../arena/Backend/Arena/Graph.hs) computes live sets backward and assigns slots in
program order. For result r, the incoming set is the union of operands and
the outgoing set with r removed. A result takes the lowest free slot after
the operands have been read. The implementation reserves slots in nested
blocks with negative keys distinct from SSA identifiers.

* Branch entry requires the condition and the union of arm captures.
  Once selected, an arm needs only its own captures and values required
  after the join. Both arms can reuse the same scratch slots. The selected
  result is read before the parent destination is written.
* A loop loads fuel and state into the driver before reusing their slots.
  The state parameter receives a fresh binding on every iteration.
  Every external body capture stays reserved throughout the loop, even
  past its last local read. The next iteration can need it again.
  The driver reads both continuation flag and next state before any
  back-edge cleanup. Zero fuel and early stop share the exit layout.
* A dead binding can refer to storage still reachable through another
  value. Dropping a reference never by itself proves that its entire
  subtree can be subtracted from a storage bound.

## Reproduction and checks

Run from the repository root with the project's GHC environment.

```sh
sh experiments/run-lifetimes.sh > warm.csv
sh experiments/run-lifetimes.sh heap > heap.csv
```

[LifetimeStudy.hs](LifetimeStudy.hs) runs 110,880 small comparisons
(462 term entries, 20 inputs, two intrinsic modes, two graph modes,
three release policies). It also compares the packed and three new layouts
on six steps and their standard predictors for both models at four inputs,
and checks extended reports in both graph modes for the new policies.
All matched the corresponding Core.Eval.run results. Each stress result
was checked against evalWith after reading the heap statistics.

[Warm CSV](LifetimeStudy.csv) uses the previous five-batch median CPU
harness with GHC -O1. Clear sites are static added instructions. Timings
exclude compilation and scheduling. No claims about compiler speed or
optimal allocation follow. The prototype rebuilds sets of occupied slots
and searches from zero for each destination.

## Recommendation

Use reuse as the baseline. Next prototype precise GC root maps at allocation
points, including loop-driver state, temporary operands and live caller
frames. Compare them with explicit clears on the same stress cases. The
current Haskell array is scanned in full, so a root map needs a runtime
that actually consults it. Until such a mechanism exists, any storage
guarantee must cover retained stale references and reclamation delay.
The existing reference and digits reports remain unchanged.
