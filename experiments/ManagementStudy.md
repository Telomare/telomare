# Accounting for the arena collector

**Recommendation.** Start with a fixed Deferred / OnFull execution profile
and require `capacityCells <= cells` for the first cost guarantee. Under
the [dispatch forecast](ArenaCost.md) this buys zero dispatch collections
and zero staging retries. Keep smaller configurations available for ordinary
execution. A capacity shortfall alone says nothing definite about success.

Keep the cost of executing the term separate from the cost of maintaining
the host session (§§8.4, 8.8–9, 15.2–4). Report both. The host still has
to reclaim storage even when dispatch never collects. For a prediction
depending only on logical arguments and the fixed profile, allow a scan
of the entire configured arena. A running session can tighten this using
one existing meter before reading the record.

## What the profile reserves

On a 64-bit host let C be configured cells, W words per bank, P parser
slots, F physical frame slots and D fuel slots. Count array payload bytes.

| Per session | Bytes |
|---|---:|
| Two value fields, including free links and unreclaimed cells | 16 C |
| Marks and work stack | 9 C |
| Parser tags and values | 9 P |
| Four banks, each with 2 W digits of 32 bits | 32 W |
| Frame, fuel, 13 machine counters and four bank lengths | 8 (F + D + 17) |

At the default limits this is 2,236,552 + 8 (F + D) bytes per session.
Count bitmap bytes, row index bytes and eight bytes per tape reference
once per shared program. The array reservation already includes retained
state, its size annotation, current allocations and garbage. Adding the
forecast cell count again would double charge them. Track occupancy
separately to decide whether those arrays suffice.

Let H be the highest surviving address after the last settlement, or C
when unknown. Let K be the forecast capacity. Use **R = min(C, max(H,K))**
for the largest prefix the session may scan on this record. When K exceeds
C this is just the array limit. Otherwise settlement has linked all holes
before the untouched increasing suffix. Allocations consume that list in
order, including batched allocations. Parser recycling prepends released
cells. Reaching a new address above H requires filling every lower slot
first, which would exceed the occupancy allowance if the address exceeded
K. A sweep rebuilds this invariant. This argument assumes the current
allocator and a valid record covered by the forecast. Use C for arbitrary
malformed streams. H is internal session history and cannot be inferred
from the boundary value alone.

Each ordinary input, candidate state or output may need a separate
8 R byte memo table. A retried state count may need another. The tables
are used sequentially. A digit buffer of at most 20 W bytes can overlap
the output table. Thus the peak temporary array allowance is at most
8 R + 20 W. [The candidate rule](ManagementBound.hs) uses value shapes
to omit impossible allocations. It also reports cumulative temporary
bytes to cover all these arrays awaiting host GC within the record.
Initialization of these arrays costs work proportional to that cumulative
amount. Charge session setup separately.

These figures exclude headers, alignment, jump objects, boxed references,
GHC stack and heap overhead, predictor allocations, callbacks and external
buffers. Logical lifetimes do not bound when GHC actually frees memory.
In particular, summing one record's arrays does not bound process RSS
across records. A physical guarantee still needs the §15.1 constants.

## Collector work

Use the [pause study](PauseStudy.md) units. Charge one per invocation,
root test, bitmap byte, swept slot and cleared mark slot, plus three per
visited cell for the pop and up to two children. Count every mark clear
once, including the ones outside collection.

* Dispatch uses [the OnFull rule](CollectionBound.hs) with entry and fresh
  cells from the forecast. With no certified survivor bound use C survivors.
  This allows one collection per allocation attempt beyond the initially
  free slots, including a failed attempt. Each costs at most
  5 + F + D + ceil(F/8) + 4 C. This charge belongs with dispatch work.
* A host pass with up to two extra roots costs at most 5 + 5 R including
  the initial clear. An ordinary input needs either a standalone clear
  or a pass if counting allocated limbs. A small total count implies
  every subtree count is small. A numeral already supplies its count.
* Below K, splitting a numeric result with a wide predecessor or counting
  an ordinary candidate with a wide count can trigger one retry apiece.
  These cases are mutually exclusive because a numeric result has zero
  candidate state. Allow a standalone clear for an ordinary candidate.
* Commit or rollback costs at most 3 + 2 R + 3 L. Bound L by the larger
  of the old and candidate retained sizes, capped at R. Allow the full
  tree plus its size numeral, counting repeated edges conservatively.
  A numeric state's annotation is the state itself. Until settlement the
  old state and annotation remain pinned even if the term ignores them.

This host score covers collector operations only. Parsing, exact node
counting, rendering, buffer initialization and external I/O are separate.
The rule assumes normal completion or a synchronous arena refusal, with
no interruption during settlement. It uses the logical result available
inside forecast evaluation. The experiment computes it independently
with the core evaluator. No survivor measurements enter the rule.

## Evidence

Run `experiments/run-management-study.sh` from the repository root.
The script builds temporary instrumented copies, leaving execution and
the CLI unchanged. [The harness](ManagementStudy.hs) checks output,
collector counters, storage and work bounds on 25 records, including
both retry paths, shared state and output, failed parsing and failed
dispatch followed by successful reuse. [Raw results](ManagementStudy.csv)
give observed counts and candidate bounds. The two failure rows use
the intended logical path for comparison. They provide no budget promise.

The replacement program returns the input as state and zero as output.
With C = 4096, the following records have identical state, input, K = 6,
one retained cell and one terminal collection. The second follows a
3,000-cell list replaced by a single pair.

| Record | H | Temporary peak bytes | Host work | History-aware bound | Static bound |
|---|---:|---:|---:|---:|---:|
| Fresh seed | 1 | 48 | 26 | 30 | 16,390 |
| After replacement | 3,001 | 24,008 | 12,010 | 12,010 | 16,390 |
| One more replacement | 1 | 48 | 26 | 30 | 16,390 |

A second program allocates a short-lived pair on each of 1,000 loop
iterations. Its dispatch score before collection is 9,008 throughout.

| C | Pinned cells | Dispatch passes | Collector work | Conservative work bound |
|---:|---:|---:|---:|---:|
| 1,003 | 0 | 0 | 0 | 0 |
| 64 | 0 | 15 | 1,110 | 249,774 |
| 64 | 32 | 31 | 5,270 | 258,552 |
| 64 | 56 | 125 | 30,250 | 264,936 |
| 64 | 60 | 250 | 63,500 | 266,000 |

The unrestricted fallback is especially loose when many cells die.
For tighter guarantees below K, the next useful result is a certified
upper bound on survivors at allocation sites, including pinned state,
active fuel, partial results and mapped frame roots. The existing
collection rule can then credit the slots each pass must free. Keep
the fallback out of admission decisions until that work is validated.
