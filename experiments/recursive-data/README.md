# Structural descent through helpers

[Recursive data proposal](../../docs/recursive-data.md) · [Fuel argument](../../proofs/termination-and-fuel.md)

A wrapper can disappear at runtime. Moving the pattern that opens it
into a helper can therefore turn a strictly descending call into a call
on the same tree. Can the compiler admit that refactoring and still
supply enough fuel?

Run from the repository root with GHC and `patch` available.

```sh
sh experiments/recursive-data/run.sh
```

[The runner](run.sh) compiles [the fixtures](Study.hs) twice. It applies
[the experimental change](descent.patch) to a temporary copy of
[Surface.Lower](../../src/Surface/Lower.hs) for the second run. Both
runs use today's type rules. No new field syntax is needed.

## The example

```haskell
data Expr = Lit Nat | Call Args
data Args = Args (List Expr)
total (Lit n) = n
total (Call args) = totals args
totals (Args xs) = sum (map total xs)
```

After specialization the recursive group contains `total`, `totals` and
a particular instance of `map`. Matching `Call` takes a strict projection
to its payload. Matching `Args` leaves that payload unchanged. The next
call passes the very same tree to `map`, which recurses on the tail and
calls `total` on the head. The unchanged edge from `totals` to `map`
is the only reason the current structural check fails.

## A bounded rule

Keep the existing classification first. If it fails, try the same
candidate choices of one argument per specialized function. For every
call within the group require a recorded origin in the caller's selected
argument. A nonempty path is a strict projection. An empty path means
the same argument. Reject unknown origins, including reconstructed
arguments.

1. Keep only the edges with empty paths. Require the resulting graph
   to be acyclic, including no self-loops. Even if some branch descends,
   another branch may loop forever at the same position.
2. Require the existing [disjointness check](../../proofs/weighted-paths.md)
   to succeed. An unchanged call covers the entire subtree. It therefore
   excludes any other simultaneous recursive call from that invocation.
3. Compute `H`, the maximum number of **vertices** in a path through
   the graph of unchanged edges. A lone function counts as one.
   The example has `H = 2`. The `Forest` fixture has `H = 3`.

A call either moves to a smaller subtree or reduces the remaining height
of its function in the acyclic graph. This establishes descent. For fuel,
collapse every run at a single tree position into one visit. Such a run
is a chain by disjointness and has at most `H` invocations. The strict
calls at its end visit disjoint descendants. Induction on these visits
gives at most one run per logical position, counting zero leaves and
repeated occurrences of shared data.

| Selected argument | Upper bound on invocations |
| --- | --- |
| Only right projections, spine length L | H × (L + 1) |
| General tree, at most M pair nodes | H × (2M + 1) |

The existing transitions-per-call multiplier still covers pending
returns and joins. Multiply the entire bound by `H`, including the base
case. For example, `count []` calling `more []` already needs two calls.
In a separate negative control I removed the multiplier and ran `Spine`,
`Forest` and `SplitTree` at input 7. All three returned unfinished machine
state in place of the direct interpreter's answer. The runner uses the
scaled version.

## Results at df15c06

Four extra programs compiled. For each, the runner compared Core with
the direct IR interpreter and an independent formula on **134 boundaries**.
It used all 65 ordered trees through five pairs, two 32-pair chains and
two states. It also checked the standard time and space predictors under
both models on three boundaries per program. The 73 existing surface
cases retained their canonical step IDs or rejection diagnostics.

Here are expanded Core sizes and measured `digits` costs on state 0,
input 2. These are units in the model. One input gives no estimate of
wall-clock performance on a compiler workload.

| Fixture | Current compiler | H | Core nodes | Time | Space |
| --- | --- | ---: | ---: | ---: | ---: |
| Inline | accepts | 1 | 1,447 | 2,536 | 43 |
| Helper | rejects | 2 | 1,588 | 2,908 | 44 |
| Tree | accepts | 1 | 505 | 614 | 19 |
| SplitTree | rejects | 2 | 650 | 948 | 20 |
| Spine | rejects | 2 | 531 | 522 | 19 |
| Forest | rejects | 3 | 966 | 2,644 | 37 |

The expression helper cost 15% more work than the inline version here.
Splitting the raw tree traversal cost 54% more. Both versions of each
pair compute the same result. Benchmark inlining unchanged calls before
choosing the more expensive lowering for common helpers.

Both compilers rejected an unconditional unchanged cycle, a cycle with
a decreasing alternative, and recursion on a rebuilt list. They also
rejected `Duplicate`, a terminating traversal that calls the same helper
twice on the same list. This last rejection is intentional. Acyclic
unchanged edges alone do not bound the number of visits to each position.

## Separate type-inference checks

`Regular` and `SwapBack` both fold successfully. In the latter, each of
two declarations reverses parameter order, restoring the original order
on the return edge. `Growing` builds a finite value whose element type
gains a list on each circuit. `GrowWalk` adds a recursive fold over that
same value and fails with an infinite type. Changing the fuel rule leaves
all four outcomes unchanged.

Before adoption, extend the specification and fuel argument, exercise
calls inside proof obligations, and test larger groups with several
candidate arguments. The experiment retains the existing 4,096 candidate
limit. It supplies no rule for overlapping calls with unchanged edges.
