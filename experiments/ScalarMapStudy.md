# Scalar map specialization

Run `experiments/run-scalar-map.sh` from the repository root. The
[driver](ScalarMapStudy.hs) compares the public arena with a plain
Deferred session executing the original tape. Both receive the same
serialized inputs and default limits. Before timing, it compares output
and checks active fuel depth to ensure the specialized path ran.
[Raw results](ScalarMapStudy.csv) include 8, 128 and 1,024 elements.

## Session results

Median CPU time per record for 1,024 elements on a Ryzen 9 9950X,
GHC 9.12.4 at -O1. Seven samples alternate execution order, with a GC
before each sample. The input repeats 0, 1, 7, 8, 9, 19, 3, 0.
Timing includes parsing, sizing, dispatch, formatting to a null sink
and commit. Preparation, session creation and external I/O are excluded.

| Expression | Tape µs | Scalar µs | Speedup | Tape pairs | Scalar pairs |
|---|---:|---:|---:|---:|---:|
| x + 7 | 274.7 | 139.3 | 1.97× | 6,918 | 2,050 |
| x < 8 | 275.1 | 127.0 | 2.17× | 6,918 | 2,050 |
| x * x + 3 | 278.0 | 142.9 | 1.95× | 7,686 | 2,050 |

Pair counts include staging. The scalar path avoids building the reversed
list and the tape's intermediate argument and control pairs. At eight
elements the measured speedups were 1.48–1.54×.

## Eligibility and limits

[ScalarMap](../arena/Backend/Arena/ScalarMap.hs) matches the full
structured graph before register reuse. It checks the boundary projections,
fuel, continuation flags, both branches of the forward loop, reverse loop
and final pair. It accepts only the supported data dependencies. A change
in lowering can disable specialization without changing program semantics.

For a spine of length n, the forward loop consumes one element each
iteration and stops on a final empty iteration. The reverse loop uses the
reversed spine as fuel and takes n iterations. Each tape location therefore
executes at most n + 1 times, including halt. Each pair constructor needs
at most one cell under the guards. Both operands of every arithmetic
operation and every arithmetic result are immediate. Projections and fuel
decrements see pairs or immediate numerals. The original state passes
through unchanged and need not be an immediate.

The scan uses the smaller of the instruction limit divided by tape length
and the available cells divided by the number of pair constructors, less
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
