# Scalar map specialization and fusion

Run `experiments/run-scalar-map.sh` from the repository root. The
[driver](ScalarMapStudy.hs) compares the public arena with a plain
Deferred session executing the original tape. Both receive the same
serialized inputs and default limits. Before timing, it compares output
and checks active fuel depth to ensure the specialized path ran.
[Raw results](ScalarMapStudy.csv) include 8, 128 and 1,024 elements.

## Session results

Median CPU time per record for 1,024 elements on a Ryzen 9 9950X,
GHC 9.12.4 at -O1. Seven samples alternate execution order, with a GC
before each sample. Timing includes parsing, sizing, dispatch, formatting
to a null sink and commit. Preparation, session creation and external
I/O are excluded.

| Expression | Tape µs | Scalar µs | Speedup | Tape pairs | Scalar pairs |
|---|---:|---:|---:|---:|---:|
| x + 7 | 274.2 | 141.9 | 1.93× | 6,918 | 2,050 |
| x < 8 | 276.1 | 130.2 | 2.12× | 6,918 | 2,050 |
| x * x + 3 | 279.9 | 147.2 | 1.90× | 7,686 | 2,050 |
| [Three maps ending in a comparison](../test/cases/ok_map_chain.surface) | 527.6 | 132.0 | 4.00× | 20,238 | 2,050 |
| [Same operations in one lambda](../test/cases/ok_map_composed.surface) | 323.0 | 133.6 | 2.42× | 9,990 | 2,050 |
| [Three maps ending in addition](../test/cases/ok_map_mixed.surface) | 600.6 | 133.6 | 4.49× | 19,470 | 2,050 |
| [Five maps of x² + 1](../test/cases/ok_map_five.surface) | 923.2 | 245.9 | 3.75× | 36,118 | 2,050 |

Pair counts include staging. Speedups combine specialization and fusion.
The three-map comparison and single lambda run the same scalar operations
on a repeating input of 0, 1, 2, 3, 9, 19, 7, 0. Five maps use 0, 1, 2, 1,
0, 2, 1, 0 to keep intermediate squares in range. Other inputs repeat
0, 1, 7, 8, 9, 19, 3, 0.

## Eligibility and limits

[ScalarMap](../arena/Backend/Arena/ScalarMap.hs) checks the complete
structured graph before register reuse. Each output must feed only the
following map or the final state/output pair. Within a map, arithmetic
reads the preceding result and may reuse constant definitions. Fusion
concatenates these operations in execution order. Each input head produces
one final head, including when an intermediate list would have a compressed
suffix of zeros.

Every map preserves the spine length n. Its forward loop consumes one
element per iteration and stops on a final empty iteration. Its reverse
loop runs n iterations. These loops are sequential, so each instruction
executes at most n + 1 times across the entire chain. On guarded inputs
all arithmetic operands and results are immediate. Only pair constructors
can allocate and each needs at most one cell. Exclude two verified (0,0)
flags per stage, which always produce the immediate numeral one. For the
five-map case this reduces the conservative dispatch reservation from
66 × 1,025 to 56 × 1,025 cells, allowing fusion at default capacity.

The scan uses the smaller of the instruction limit divided by tape length
and the available cells divided by the number of potentially allocating pair constructors, less
one. This conservatively reserves enough capacity for ordinary execution
without collection. Tight limits simply run the tape, which decides the
actual outcome. The scan also rejects tagged heads, wide tails, results
at or above 2^63 and square operands at or above 2^31. A numeral tail of
length m contributes m zero heads. A tail exceeding the remaining allowance
falls back immediately.

Until all checks succeed, only the idle traversal stack is written.
On success the arena reads those immediate results in reverse order and
uses the canonical pair constructor. There is no extra array or change to
root maps. A miss can add a bounded prefix scan before dispatch. The
forecast still describes the original tape and checked execution uses it
directly. These are logical resource checks, with no elapsed time guarantee.
