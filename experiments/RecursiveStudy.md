# Recursive sharing in the unchecked arena

The [driver](RecursiveStudy.hs) compares `prepare (cStep c)` and
`prepareCompiled c` on the same compiled surface program, with default
limits and the public session API. Run from the repository root.

~~~sh
cabal build
out=$(mktemp -d)
cabal exec -- ghc -O1 -package newlang -outputdir "$out" experiments/RecursiveStudy.hs -o "$out/run"
"$out/run"
~~~

## Session measurements

Median CPU time per record in µs, GHC 9.12.4 at -O1. Nine samples
alternate order with GC before each sample. Timing includes parsing,
sizing, dispatch, formatting to a null sink and commit. Compilation,
session creation and external I/O are excluded. Before timing, the
driver checks identical output and verifies that only the tape entered a
loop. [Raw measurements](RecursiveStudy.csv) include smaller inputs.

| Program | Input | Tape µs | Sharing µs | Tape pair allocations | Sharing pair allocations |
|---|---:|---:|---:|---:|---:|
| Fibonacci | 7 | 9.25 | 0.33 | 397 | 1 |
| Fibonacci | 20 | 4614 | 0.54 | 203825 | 1 |
| Fibonacci | 21 | 7397 | 0.57 | 329778 | 1 |
| Split | 1027 | 488 | 0.58 | 22581 | 1 |
| Split | 4096 | 1988 | 0.45 | 90099 | 1 |

The speedup comes from avoiding repeated subtrees and lowering overhead
per distinct call on a single core. These small numeric recurrences have
substantial overlap. Pair counts include staging and are cumulative.

## Resource checks

[Lowering](../src/Surface/Lower.hs) inspects the complete sized step,
the measured function in tail form and both continuations. The plan
travels with the term that produced it. A replaced term invalidates
the link. A successful match establishes two strictly decreasing child
arguments and the order in which the machine evaluates them.

The [analysis](../src/Backend/Arena/Recursive/Analysis.hs) follows the
scheduled slots and the same root builder used to encode the collector
maps. It checks each transition's input and output shapes, counting
instructions and distinct reachable pair cells at possible allocations.
A scalar captured across a back edge needs no cell. A suspended first
call saves its argument with a zero tag, so only the stack link costs a
cell. The second saves the previous answer with a nonzero tag, costing
two cells. The analysis charges the larger visible frame to the stack
bound and keeps the remaining local peak as an allowance. It rejects
unclassified captures or transitions.

The [evaluator](../src/Backend/Arena/Recursive.hs) merges pending calls
by adding their multiplicities and retaining the largest incoming stack
cost. The largest key can be removed permanently because every child is
smaller. Each logical join accounts for a descent, a resumption, a combine
and one extra base case. This gives the original tape instruction count
and loop fuel requirement even for calls skipped by sharing.

Each entry packs the argument, weight and stack cost into one existing
traversal word. At most 256 expansions and two million logical joins
are considered. The arena can take back the stack immediately on a
miss. No heap cells are written during speculation. The ordinary tape
handles all unsupported inputs and tight budgets. Session reports count
the actual execution. This optimization leaves the forecast and checked
execution models unchanged.
