# Reclamation between steps

**Recommendation** — use Deferred as the next experimental host default.
It removes most of the cost of reserving a large arena without requiring
an address table. Keep Indexed available for workloads that retain sparse
state at high addresses. The current `open` entry point still selects Full
so the earlier measurements remain reproducible. Use `openWith` to select
a policy explicitly.

## Warm CPU per step

The [recorded run](ReclaimStudy.csv) uses microseconds in this table.
It includes input, execution, output checking, commit and reclamation.
Arena reservation and program preparation happen once before timing.

| Workload | Cells | Full | Prefix | Deferred | Indexed |
|---|---:|---:|---:|---:|---:|
| Replace five items | 64 | 3.07 | 2.38 | 1.93 | 1.92 |
| Replace five items | 65,536 | 963.48 | 2.41 | 1.88 | 1.86 |
| Replace 200 items | 416 | 52.96 | 53.29 | 40.74 | 41.16 |
| Replace 200 items | 65,536 | 1,015.17 | 52.92 | 40.38 | 41.45 |
| Build 24 items in a loop | 65,536 | 949.99 | 4.22 | 2.51 | 2.63 |
| Keep one cell at a high address | 65,536 | 930.35 | 159.93 | 37.66 | 5.02 |

The large speedups apply to mostly empty arenas. The five-item replacement
swept 327,680 slots under Full and 14 under Deferred. At high occupancy,
replacing 200 items peaked at 404 cells in a 416-cell arena and saved
about 23% CPU with Deferred. The smaller gain is more representative
when most of the reserved storage is actually needed.

## Policies

* **Full** is the original five boundary collections. Each clears marks,
  traces the roots and rebuilds the entire free list. The size and
  formatting tables also cover the full capacity.
* **Prefix** keeps all five collections but tracks the highest address
  that could be occupied. It restricts clears, sweeps and temporary
  tables to that prefix. Slots above it form a linked free suffix.
  Sweeping downwards prepends holes in ascending order, so allocations
  prefer low addresses. The prefix shrinks to the highest survivor.
* **Deferred** uses the prefix allocator and postpones collections.
  It still collects at commit or rollback, under dispatch pressure and
  after allocating extra limbs while counting input. Splitting a result
  or counting a candidate state may need temporary cells. On exhaustion,
  the host discards partial work, collects with the original roots and
  retries that phase once. Neither phase reads input or writes output.
  The host never retries dispatch or a sink operation.
* **Indexed** uses the same deferral policy with a dense table of
  allocated addresses. Marking follows heap edges. Sweeping compacts
  the address table and returns dead cells to the existing free list.
  Surviving objects stay in place. Parser limb recycling also removes
  the corresponding entries. The size and formatting passes reuse
  one persistent memo table, reading entries only after visiting the
  corresponding cells.

On a 64-bit host Indexed reserves 8 bytes per cell for addresses and
8 bytes per cell for the reusable memo table. That totals 1 MiB at
65,536 cells. Full and Deferred already use temporary memo tables, so
this is the persistent reservation, not a measured increase in peak RSS.
Prefix and Deferred add one address counter. They can still scan a large
empty gap below the highest survivor.

The sparse test creates a 10,000-item input, constructs a one-cell state
above that input, then preserves the state across small calls. Deferred
swept 10,003 slots per call. Indexed swept five. In another test the
high address died after replacing a 200-item state with five items.
Deferred recovered from 205 swept slots to 14 on the following call.

All policies are synchronous. Deferring a pass reduces work at common
boundaries. It does not spread a collection over a fixed number of
instructions or guarantee a maximum pause independent of live state.
An additional retry can raise temporary occupancy. The existing instruction
limit still excludes host and collector work.

## Verification

Run `sh experiments/run-reclaim-study.sh > reclaim.csv` from the project
root. [The driver](ReclaimStudy.hs) measures five CPU batches after warmup
and reports the median batch and its cumulative RTS allocation per step.
The table's sweep counts exclude mark clearing and memo initialization.
The CSV records those sweep counts and the other arena counters from a
representative warmed call. Two runs agreed on the non-timing arena fields.

The four policies agreed across 6,284 record attempts, including tight
capacities, malformed records, shared state, multi-limb inputs and
forced collection. The comparisons cover output, failure status, retained
cell count and size traversal counts. Each policy also passed injected
read, write and flush failures and instruction-limit rollback checks.
The original stateful host, boundary and control studies passed again.

Implementation lives in [Machine.hs](../arena/Backend/Arena/Machine.hs), [Session.hs](../arena/Backend/Arena/Session.hs)
and [Boundary.hs](../arena/Backend/Arena/Boundary.hs). No production evaluator or cost model
changed. Before choosing a pause bound, measure tail latency as retained
state grows and include the cost of tracing every reachable cell.
