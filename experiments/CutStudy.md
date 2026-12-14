# Sharing one-link suffix counts

**Use StrictCut as the experimental baseline.** It eliminated every
same-iteration duplicate count identified by the [profiler](ProfileStudy.md)
on these inputs. Peak live cells stayed unchanged on all 19 workloads.
The production engines and admission rules are unchanged.

## How sharing works

For a parent with N logical nodes, let R be the count after removing
one link. The right child has R nodes and the left has (N − 1) − R,
using saturating subtraction. This also works for zero. Both projections
can therefore use the same R when they describe the same parent.

The [pass](../arena/Backend/Arena/Planner/CutPlacement.hs) runs after branch placement and loop field
trimming. It matches the complete guarded count expression, including
the prefix test, length, node count, distance and value. A structural
key uses globally unique variable names. A candidate containing a binder
is skipped. There is no runtime table or tree comparison.

* BuiltState is the [previous baseline](StateStudy.md).
* BoundCut reuses a count already bound by an enclosing let. This
  catches the common case where the right projection comes first.
* StrictCut also recognizes the count inside the left projection's
  subtraction. The subtraction needs that operand, so the pass can bind
  the guarded count immediately before the subtraction. The ordinary
  optimizer inlines a single use again.

A later branch can read a binding in scope. A binding introduced inside
one arm stays there, and each iteration computes its own local bindings.
The pass never pulls a traversal out of a conditional or loop body.
Sharing preserves the cheap numeric path and each projected operation's
original allocation accounting.

## Results

The table gives predictor dispatch at capacity 65,536 and allowance 32.
The last column measures the reduction from BuiltState to StrictCut.

| Input | BuiltState | BoundCut | StrictCut | Reduction |
|---|---:|---:|---:|---:|
| Reverse 8 | 46,612 | 42,736 | 35,287 | 24.3% |
| Reverse 16 | 289,960 | 264,348 | 207,299 | 28.5% |
| Sum 6 | 97,444 | 92,522 | 77,761 | 20.2% |
| Sum 12 | 516,136 | 487,276 | 398,679 | 22.8% |
| Fibonacci 5 | 145,999 | 141,245 | 119,003 | 18.5% |
| Fibonacci 7 | 582,024 | 560,482 | 465,188 | 20.1% |
| GCD (34, 21) | 4,695 | 4,623 | 4,623 | 1.5% |

For reverse 8 the number of executed suffix traversals fell from 29
to 15. Sum 6 went from 83 to 49 and Fibonacci 5 from 168 to 99.
GCD executed no suffix traversals in any mode. Sharing also removes
some surrounding tests and arithmetic.

The generated tape shrank from 7,942 to 7,780 instructions for reverse,
20,738 to 20,248 for sum and 30,874 to 30,218 for Fibonacci. On reverse
16 fresh cells fell from 63,628 to 46,443 and collections at 4,096 cells
from 15 to 11. The [high water](CutSpace.csv) with collection at every
allocation remained 169 cells. Longer lifetimes could still increase
peak storage on other programs.

In the [local timing sample](CutTiming.csv), warm flat arena execution
fell from 3.66 to 2.66 ms on reverse 16, 6.85 to 5.29 ms on sum 12 and
8.55 to 7.02 ms on Fibonacci 7. Generation, printing, parsing and
preparation together took about 309 ms for StrictCut on Fibonacci 7.
These timings vary and presume reuse to recover setup costs.

## Guard and correctness checks

The guard probe returns the original state on a zero head and swaps
children otherwise. Both modes executed zero cuts on zero fuel and on
the unchanged arm. The swap arm went from two cuts to one, reducing
dispatch from 6,753 to 5,382. A separate choice between two single
projections retained one cut on either executed arm and identical
dispatch. The [profile](CutProfile.csv) records each site.

The [driver](CutStudy.hs) ran 5,508 serialized comparisons for the two
new modes across three window configurations. The [57 benchmark rows](CutStudy.csv)
include independent dispatch and storage models, answer checks in both
engines and instruction limits at the prediction and one below.
The 45 profiled cases include the guard probes and larger inputs.

## Next experiment

On reverse 16 the remaining suffix counts cost 90,618 instructions and
storage surveys cost 107,909 of 207,299 total. Test a single traversal
that returns both child descriptions when the same branch demands them.
Compare the existing [joint survey](ChildStudy.md) with StrictCut on
single-child and numeric paths as well as compiled loops. The profile
establishes the costs of the two operations, but how often one traversal
can replace both remains open.

~~~sh
sh experiments/run-cut-study.sh > /tmp/cuts.csv
diff -u experiments/CutStudy.csv /tmp/cuts.csv
sh experiments/run-cut-study.sh profile > /tmp/cut-profile.csv
diff -u experiments/CutProfile.csv /tmp/cut-profile.csv
sh experiments/run-cut-study.sh space > /tmp/cut-space.csv
diff -u experiments/CutSpace.csv /tmp/cut-space.csv
sh experiments/run-cut-study.sh timing > /tmp/cut-timing.csv
~~~

The [joint survey study](JointStudy.md) tests this approach on compiled loops and branch probes.
