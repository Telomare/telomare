# Structured graphs for core programs

**Use a structured SSA intermediate representation with explicit branches
and loops.** On eight recursive predictors, the experimental graph interpreter
ran 3.1–3.9 times as fast as the current prepared evaluator. Recovering
conditionals was the decisive change. Sharing and pair elimination alone
reduced the static instruction count substantially but gave mixed CPU results.

## What the prototype represents

[Graph.hs](../arena/Backend/Arena/Graph.hs) takes Core.Library.Code after library recognition.
A block binds numbered values once and returns one or more references.
The top-level argument is reference zero. Composition passes a reference.
A pair evaluates both children from the same argument. A projection of a
known pair aliases a child, even when that child has multiple uses.
For example, given a nontrivial f, the term

```
Pair f g >>> Pair Fst Fst
```

can compute f once, omit g and construct only the final pair. The existing
tree optimizer declines substitutions that would duplicate f. Totality
permits dropping unused computations. Numeric compression preserves logical
projections. Conversely, rebuilding a value from its projections is unsafe
in general because pairing the two projections of zero produces one.

The builder interns identical simple operations in scope. Branches inherit
their parent's available values. Definitions in a child cannot escape except
through its result. Backward reachability removes unused instructions and
propagates references captured by nested blocks. The verifier checks unique
definitions, dominance and scope before physical slot assignment.

A repeat takes separate fuel and state references. Its body binds the current
state and returns a flag and next state. Zero fuel returns the state without
entering the body. A zero flag exits with the new state. Otherwise the next
iteration takes the tail of the fuel. Both the input pair and the body's
result pair can disappear. This keeps a structured back edge with one
loop-carried state, without a general control-flow graph or arbitrary jumps.

A choice tests one value and runs just the selected block. The prototype
recognizes the complete two-repeat expansion of Core.Term.cond after
intrinsic selection. When the test is zero, the first repeat passes (1,x)
through and the second computes f x. Otherwise the first stops at (0,g x)
and the second passes g x through. Both arms therefore receive x directly.
This exposes enclosing pair definitions inside each arm. Unmatched patterns
remain general repeats. This rule applies equally to steps and predictors.

## Measurements

[Full CSV](GraphStudy.csv) includes static counts and warm CPU and allocation.
The rows below use the digits model. CPU times are microseconds per call.

| Predictor | Current prepared | Basic graph | With choices | With slot reuse |
|---|---:|---:|---:|---:|
| Reverse 64 | 4,238 | 3,462 | 1,142 | 1,154 |
| Sum 32 | 7,300 | 8,406 | 2,101 | 2,032 |
| GCD, index 8 | 600 | 594 | 194 | 191 |
| Fibonacci 7 | 12,425 | 14,604 | 4,178 | 3,820 |
| Ignore 32 ones | 6.4 | 49.6 | 26.2 | 26.0 |

For reverse the ordinary core evaluator runs a tree with 35,199 operations,
including 7,904 pair constructors and 1,625 repeats. Basic lowering leaves
18,268 instructions. With choices, 5,275 remain, including 1,678 pair
constructors, 205 repeats and 703 choices. These are static counts across
all blocks, independent of which paths run.

Across both models on the four recursive workloads, basic lowering removed
48–49% of static instructions. Basic graph execution was slower than the
ordinary core evaluator on digits sum and Fibonacci. With choices the
reduction reached roughly 85%. The final graph allocated 2.0–2.6 times
less cumulatively than the prepared evaluator. Ordinary recursive steps
ranged from essentially equal CPU for GCD to 1.68 times faster for
Fibonacci. The tiny constant step grew from 6 to 18 ns with frame setup.

The prepared evaluator recognizes initial storage and spine scans. The
graph runs those definitions as ordinary core. This explains an important
limitation of the general path on input-heavy programs. Keep the existing
scan rules available as implementation choices in a future backend. This
experiment does not establish performance on large compressed inputs.

Slot reuse overlays sibling blocks and reserves earlier parent bindings.
It reduced reference Fibonacci's frame from 43,333 slots to 4,152.
Wall-clock gains are not implied by the slot count. Unused slots can retain
old values, and parent bindings stay reserved after their last use.
The prototype uses a mutable array in Haskell with one frame per invocation.
No peak residency or native machine-code performance claim follows.

## Checks and reproduction

Run `sh experiments/run-graph-study.sh > graph.csv` from the repository
root. [GraphStudy.hs](GraphStudy.hs) compiles from source with GHC -O1.
It compares 334 small term entries on 20 values with intrinsic recognition
on and off, both graph modes and both slot layouts. Each unpacked result
is compared with the plain interpreter and each packed result with its
unpacked counterpart. This gives 53,440 checks, with some overlapping terms.

Six step workloads and their standard predictors for both models are
checked at the timed size and three smaller inputs against ordinary core
execution. Extended reports are checked separately against preparePredictor
at all four sizes. The workload definitions and five-batch median harness
come from [PredictionPerformance.hs](PredictionPerformance.hs). Compilation
and graph construction are outside the timed region. CPU and cumulative
RTS allocation include frame setup. The core baseline uses library intrinsics
and no scan shortcuts. The prepared baseline includes scan shortcuts.
All timed paths return strict values without decoding or rendering.
Empty prepared count fields indicate unavailable plan statistics.

## Next decision

Keep structured choice in the backend from the start. Preserve it directly
where the frontend knows it and retain exact recognition for imported core.
Next investigate last-use analysis across choices and loops. Compare slot
counts, peak live heap and CPU with this simple frame layout, including
an early exit and a large value used in only one branch. A loop capture must
remain available on every back edge. A branch-local value should be
reclaimable when that branch exits unless it reaches the result.

This experiment checks values only. Sharing, eliminating work and changing
lifetimes all affect resource accounting. The reports measured here still
describe the original models. Before publishing backend bounds, use one
implementation plan for execution and cost generation as required by
spec §§7.4–7.6, including frame storage and any delayed reclamation.
