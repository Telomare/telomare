# When does the prover have to split?

The baseline includes the four changes from the [performance study](ProverPerformance.md).
Production now uses **backward demand analysis followed by intervals
for literal branches**, with a clean retry if precision is lost. This
study reproduces the baseline and alternatives in temporary copies.

## Workloads and results

Let a and b be the two boundary sizes. Construct n list elements, each
`if (a+j)*b then 1 else 0` for j from 1 to n. The threshold variant uses
`(a+j)*b > 2`. Check the list's spine length by numeric equality, the
first element by `fst x < 2`, or every element by `List (\\h -> h < 2) x`.
The elements are all flags. Neither the spine length nor the range of a
flag requires knowing which guards succeed.

For direct product tests every condition is equivalent to b being positive.
The baseline gives each distinct nonlinear product its own
unknown. At each test it can split all existing worlds into two. The
remaining proof is then repeated in every surviving world. The spine
case took 0.24, 6.73 and 67.82 ms at 5, 9 and 12 flags in one run.
Even before hitting the main budget, checking all elements at 9 and 12
flags returned an unproved annotation. Symbolic unfolding also has a
separate finite allowance shared across branches.

Median prover CPU time in milliseconds at 15 flags, rounded. Each
"budget" entry reached the existing 400,000-statement limit.

| Assertion | Baseline | Demand | Product | Intervals | Production |
|---|---:|---:|---:|---:|---:|
| Spine | budget | 0.007 | 0.194 | 0.08 | 0.007 |
| Spine, threshold | budget | 0.007 | budget | 0.124 | 0.007 |
| First element | budget | 0.006 | 0.186 | 0.080 | 0.006 |
| All elements | budget | budget | 0.388 | 0.206 | 0.213 |
| All elements, threshold | budget | budget | budget | 0.263 | 0.273 |

At 64 flags the integrated version took 0.029 ms on the direct spine test
and 2.54 ms on the threshold test of every element. Across the 31
valid programs, median proof time went from 16.84 to 15.32 ms and
allocation from 126,108 to 111,030 KiB in the integration run. These examples
expose particular sources of growth. They give no general polynomial
bound. Timing for very small inputs is especially sensitive to noise.

## Why the alternatives differ

**[Demand](branch-demand.patch).** Walk the main block backwards with
three levels of demand per binding. No demand allows dropping a pure
computation. Spine demand permits replacing a pair's head with zero and
keeping its tail's spine. Whole demand preserves both fields. Take the
maximum across uses and across alternative branches. A numeric comparison
needs both lengths. A first projection conservatively demands the whole
input, while a second projection passes its demand to the input. The
elaborator can already project the first element of a constructed list
before this pass. That explains the cheap first-element case.

Keep calls, their full arguments, assumptions, obligations, decrease
checks and failure statements, including inside otherwise unused
expressions. A conditional can disappear only if its result is unused
and neither arm retains any statements. Its guard's proof-relevant work
must still survive. An induction on this transformation should establish
agreement of every demanded observation and reachability of every
obligation. The transformation is confined to verification of step.
A call consuming the list demands the whole input, so inspecting all
elements still causes splits.

**[Product](branch-product.patch).** When a test reads a recorded
product directly, split on the signs of the two natural factors and
record the implied sign of the product. For this family a+j is positive
and the first split settles b. All remaining tests can use the same
fact. This is an exact identity but says little about a positive
threshold. In other programs testing two unknown factors may introduce
additional cases. I would keep this as an independent experiment.

**[Intervals](branch-join.patch).** For a conditional with two literal
results and no statements in either arm, a fresh numeral between the
literals includes all concrete outcomes. A pure equality or comparison
immediately supplying such a guard can itself be represented by a flag
in [0,1]. Otherwise evaluating the comparison would split the world
before the conditional. Each replacement uses a distinct variable.
The predicate that each flag is below two can now be proved without
deciding any of the guards.

This loses correlations. For example, the range [0,1] cannot establish
that the flag equals one exactly when the original guard holds. The
prover accepts a successful abstract pass only if every obligation
succeeded within budget. Otherwise it retries the main proof from the
same pre-trial state, including a fresh world, original lemma cache and
original budget. The test harness checks this with a correlated claim.
A retry can cost an extra proof pass. Production disables both optimizations
for the retry and uses the baseline proof prefix. This also protects
existing acceptance when slicing changes available proof facts.

## Verification and reproduction

Run from the repository root.

    cabal build --offline lib:newlang
    sh experiments/run-branching.sh

The [runner](run-branching.sh) uses the same pre-elaborated IR timing
method as the [performance study](ProverPerformance.md). It applies
patches in temporary directories and compares full prover reports for
55 surface cases and 5 examples. The product experiment remains separate.
Each version rejected seven false claims, including a
failing annotation in either possible arm of a discarded list head.
All experimental variants matched the fixture reports, accepted the
correlated claim, passed the arithmetic, induction and refinement probes,
and passed 17,712 interpreted checks of accepted generated programs.

The shared-binding check generates 288 programs with a conditional
binding used twice in a list. Either arm of a second conditional can
contain an annotation on that binding. The enclosing obligation asks
only for list length. The only input observations are zero tests on the
two boundary sizes. The direct interpreter therefore supplies an exact
oracle using the four combinations of sizes zero and one. The runner
requires acceptance to match this oracle for every generated program.

All variants passed all 288 shared-binding checks. The compiler suite
also compares generated steps with and without successful annotations.
See the [coverage argument](../proofs/obligations.md#demand-and-interval-reasoning-in-step)
for the conditions on replay and demand. The tests remain finite.
