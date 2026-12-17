# Resource bounds over all states and inputs

The compiler first tries [abstract execution](../src/Core/Symbolic.hs)
of the cost program. If that is inconclusive, it tries a
[recurrence analysis](../src/Core/Recurrence.hs) of the instructions
translated by the predictor. Both give upper bounds on the fields of
the generated cost report. Combining this result with
[predictor soundness](resource-prediction.md) bounds execution of the
selected step. The argument assumes the usual core semantics, arithmetic
library definitions and semantics-preserving simplification.

## What depends on the boundary?

For state `s` and input `i`, let `x = ((|s|,|i|),(s,i))`. Its logical size
is `L = 2*(|s|+|i|)+3`. Write `D = digits(L)`. In particular `D >= 2`.
The [wrapper](../src/Core/CostProgram.hs) starts the description at width
`(L,(D,2^D))`. Its initial storage reserve `H0` is the compressed size
of `x` counting shared cells once per occurrence.

The ordinary wrapper and `localReport` share the same `account` definition.
The local version takes the boundary and width as arguments and uses
zero for the inherited reserve. This removes two scans from the analysis.
The reserve only occurs in the final addition to space, so the final
upper bound must add it back exactly once. The local result is

```text
(value, ((time, min(peak, allocation)), (peak, allocation)))
```

An allocation bound therefore also bounds additional space if information
about the peak is lost. The value component has no bearing on the
choice of plan. Equality of results comes from the independently checked
[mapping laws](../surface-language.md#optimizing-maps).

## Why the abstract execution covers all boundaries

Fix any valid boundary and its `D`. Each abstract value denotes a set
of possible logical trees at that width.

* `Unknown` contains every tree.
* `Cell a b` contains every pair of a member of `a` and a member of `b`.
  A positive numeral also denotes a pair with head zero.
* `Number n u` contains numerals at least `n`, with optional upper
  bound `u = a+bD` for nonnegative coefficients.

Initially the two data components are unknown and the sizes are arbitrary
numerals. The width components have respective lower bounds 3, 2 and 4,
and the middle component is bounded above by `D`. This includes the exact
arguments supplied by the wrapper even though the abstraction forgets
some relationships between them.

Each operation preserves inclusion. Pairing and projections follow the
tree definition. A numeral tail decrements the lower bound and can
decrement a positive constant coefficient of the upper bound. An
uncertain test joins both results. The join takes the smaller lower
bound and an upper bound covering both alternatives, pairs corresponding
children when possible and otherwise allows any tree. Arithmetic shortcuts
match complete library definitions. For example, addition prepends as
many zeroes to its left operand as the right operand has spine nodes.
The analysis adds numeral bounds when both operands are numerals. With
an arbitrary left operand it allows any tree.

For a repeat, zero fuel returns the seed. When zero fuel is possible,
the join includes the seed. The body yields a flag and a new state.
A zero flag exits, a nonzero flag continues with one fewer fuel node,
and an unknown flag admits both results. Continued execution needs a
constant upper bound on remaining fuel. A guaranteed first-iteration
exit needs no such bound. Exceeding 64 unrollings per loop or the
500,000 instruction analysis budget gives an inconclusive result.
No unfinished path supplies a successful bound.

## Input-sized traversals

The second analysis uses the same `compile` call as `translate` in
[CostProgram](../src/Core/CostProgram.hs), including the choice of
intrinsics. It follows the charges in that translation. Changes to
the predictor's pricing or width rules require reviewing these bounds.

Let `m` bound the incoming description's magnitude. It bounds every
right-spine length within the value, and the magnitudes of stored
child descriptions. Initially `m = L`. Projecting a child restores its
description or inherits the parent width. Pairing sets the magnitude
to the larger of the left magnitude and one plus the right magnitude.
The digit count tracks this maximum, increasing by one if the new
magnitude reaches the next power of two. Trimming children and refining
storage caps preserve the width invariant.

For each instruction the compiler bounds the result magnitude and
the largest magnitude encountered by lines `a+b*z`. The variable `z`
is initially `L` and is local to the body when analyzing a loop. Time
and allocation each have the form `u(z)+v(z)*B`, with two such lines
and a common digit bound `B >= 2` chosen later. Composition passes
the first result to the second instruction, adds charges and covers both peaks.
Coefficientwise maxima safely cover alternative magnitudes because all
quantities are nonnegative.

### Logical shape and accumulator growth

The compiler separately tracks the shape of the logical value. This
survives the predictor forgetting child descriptions. `Empty` proves
zero. A `Leaf` bounds all spines in its value, keeps a separate bound
on the outer spine and can carry a proof that the value is a numeral.
A `Fork` proves a nonempty pair and
describes each child. Its outer spine has one more node than its
right child's spine, regardless of the size of the left child.
The height of a value bounds every contained spine. A pair has height
`max(height(left), 1+height(right))`. To bound analysis work on shared
trees, a fork that would exceed 256 shape nodes collapses its children
to their height and numeral facts. This can lose precision.

At a loop entry the seed supplies a candidate shape for the payload.
Replace both bounds at every leaf by a fresh variable and analyze one body
step. Join the candidate with the payload returned by the body, keeping
only common forks, zeros and numeral facts. Include early exits too.
Replace leaf heights by the variable again and repeat until the shapes
agree. Each retry removes a fork or weakens a zero or numeral fact.
The stable shape contains the seed and covers the result of every step
from that shape. If any retry cannot bound the body, the proof fails.

Let `p_0` bound the heights of the seed fields at the leaves of this
stable shape. If a field lost structure, include its entire initial
height. The compiler checks that the body maps leaf heights bounded
by `p` to heights bounded by `p+delta` for a constant `delta`. This
calculation uses logical shapes alone. Even a description inherited
from a larger parent cannot enlarge the logical value. By induction
after at most `N` trips the leaf heights are at most `p_0+N*delta`.
This excludes temporary control flags and the common tuple structure
from the growth charged at each iteration. A later loop can project
its fuel from this result.

### Shared potential for two spines

The [transfer checker](../src/Core/Potential.hs) can strengthen the
outer length bound when a loop moves one node per iteration. For
source `s` and accumulator `a`, let `P = spine(s) + spine(a)`.
The checker considers both possible orders of these two fields.
It evaluates the compiled body with a symbolic nonempty source
`(head,rest)` and a separate symbol for the accumulator. A successful
step must return a positive flag, the exact source tail and a new
accumulator of the form `(value,a)`. Thus

```text
P_next = spine(rest) + 1 + spine(a) = P
```

The new head may be unknown. Losing track of the tail, accumulator or
flag prevents this proof. The checker follows a one-shot conditional
only when the symbolic test determines which branch executes.

* A counted loop takes its fuel from the source field of the incoming
  pair. The source and fuel empty together, leaving the accumulator
  in its original field and zero in the other. The proof also covers
  an initially empty source.
* A guarded loop builds its fuel by prepending one node to the same
  source expression used in the seed. After all moves, one fuel node
  remains. A second symbolic check with an empty source must show an
  immediate stop returning the accumulator alone or paired with zero
  in a known order.

In either case the returned accumulator's outer length is bounded by
the sum of the two initial spine bounds. A subsequent loop can use
this smaller fuel bound, as in [reverse and project](../examples/surface/ReverseProject.surface).
Projecting a head discards the outer length bound because that element
can itself have an arbitrarily long spine. If the transfer check fails,
the ordinary growth recurrence still applies.

### Instruction charges

* Zero and first projection cost one time unit. A tail split costs at
  most `B` in both fields, including the special prices for 1 and 2.
  Pairing adds the two subcomputations and at most `B` for construction.
  A proven pair in the head rules out numeral compression, so the
  construction then costs one.
* For the digits model, a right operand with spine length bounded by
  a constant `k` has physical work at most `k`. Addition increases magnitude
  by at most `k`, with allocation at most `k+B` for ordinary prefix
  construction or a numeral. Truncated subtraction preserves the
  magnitude bound and allocates at most `B`. These operations charge
  one plus allocation plus at most `k` and `2k` work respectively.
  Less-than and equality use at most `k` work, one base time unit and
  at most one result digit.
* Addition also admits a bounded numeral on the left and an arbitrary
  numeral on the right. The right operand's physical work is then at
  most `B`. The left operand has no ordinary prefix, so the result
  remains a numeral, grows by at most the left operand's bound and
  costs at most `B` to allocate. The [length example](../examples/surface/Length.surface)
  uses this rule for `1 + length xs`. Either operand losing its numeral
  proof blocks this rule. Other intrinsics remain inconclusive here.
* A repeat whose body explicitly returns a zero flag makes one test
  and at most one body call. Only one split can cost anything. Empty
  fuel skips the body and positive fuel makes the initial split free.
  This covers the repeats
  implementing conditional branches even when the tested value is large.
  When two such tests occur in sequence, keep the outcomes of the first
  separate until the second has consumed its flag. Join the reachable
  payloads and take the larger charges component by component.

For a general repeat let `N` bound the first child's spine length. Each
continuing iteration consumes one node. The body can replace the
payload but cannot reset the fuel. Require a body result bound at most
`m+g` for constant `g`, and body charges `T` and `A` independent of
`m` at fixed `B`. For these charges and widths the local variable can
bound both the incoming description and every logical field, since
the description covers all spines. Write `m_j` for the magnitude of the current loop
pair after `j` continuations. Rebuilding this pair adds at most one.

```text
m_0 <= m
m_(j+1) <= m_j + g + 1
m_j <= m + j*(g+1) <= m + N*(g+1)     for 0 <= j <= N
```

The last line also covers a payload returned early, since entering
the body requires at least one remaining fuel node. Substituting this
bound into the body's peak covers transient magnitudes.

Each body call costs one fuel test plus the body charges. Splitting
the current pair costs zero because its head is positive fuel. On a
continuation the flag is also positive, so splitting the body result
is free. Taking the fuel tail costs at most `B` and rebuilding the loop
pair costs one while fuel remains. A stop instead costs at most `B`
for splitting the body result. Charge `1+B` per call for these operations.
Only the last decrement can rebuild a pair with an empty head. Reserve
an extra `B` once for this case, then one test and up to `B` for the
empty-fuel exit. The resulting amortized bounds are

```text
time       <= 1 + 2B + N*(2 + T + B)
allocation <=     2B + N*(1 + A + B)
```

A proven guarded transfer stops while fuel is positive, so the terms
outside the products can be dropped in that case.

If the whole step's peak magnitude is bounded by `a+bL`, set
`q = max(1, b+ceil(a/3))`. Since `L >= 3`, the peak is at most `qL`.
We can therefore use `B = D + digits(q-1)`. Expanding the charges
gives formulas of the form `a+bD+cL+dLD`. Additional space uses the
allocation bound. Sequential traversals compose by substitution.
An inner traversal whose cost depends on the current payload fails
the fixed per-iteration charge check.

## Time bounds for one record

The interpreter knows the exact node counts `S = |state|` and `I = |input|`.
[`timeBound`](../src/Core/Recurrence.hs) runs the same recurrence rules
with three independent variables in each line, `a + bS + cI + dL`. At
the boundary, `L = 2(S+I)+3`. The logical shape is a pair of pairs. The
first contains numerals with spine lengths S and I. The second contains
arbitrary trees whose heights, and hence all their spine lengths, are
bounded by S and I respectively. This follows by induction on node
count. Projecting the input can thus give a loop bound of I even though
its description may still inherit magnitude L.

The loop induction still uses one fresh variable to bound all its
fields. On return, the separate trip count and magnitude lines are
substituted as before. All coefficients are nonnegative. Let the peak
magnitude line be H and the time charge be U + V·B. Evaluating all
three lines at the actual sizes gives a valid time bound
`U + V * digits(H)`. The peak includes the initial L, so B is at least
two. This avoids rounding H up to a multiple of L.

This analysis also uses known constructor shapes to bound
[`price`](../src/Core/CostProgram.hs). It returns zero for an empty value
or a nonzero head in either of the first two positions. A pair with an
empty tail costs at most one digit. A fork proves a nonzero value even
if it represents a compressed numeral. An unknown head supplies no such
proof. Construction and explicit tail projection still cost at least
one time unit. A split inside a one-shot loop can use zero when the
tail's price is known to be zero. Other cases keep the ordinary width
bound. These refinements apply only to whole-step admission. Stored
contract charges and the ranking of build candidates are unchanged.

Both this bound and the ordinary all-inputs formula independently cover
the published time field. Taking their pointwise minimum preserves
that inequality. An upper bound above the ceiling cannot establish
rejection. The host next tries a lower bound.

### Mandatory traversal work

[`timeLowerBound`](../src/Core/LowerBound.hs) checks the compiled
instructions selected for the same model. It uses the inequality

```text
mandatory work <= modeled execution time <= predictor time
```

The second inequality follows from [predictor soundness](resource-prediction.md).
The first counts only operations known to execute. In particular, both
branches of a pair execute, so the analysis may add their lower bounds.
It never adds alternative paths of a conditional.

The lower bound checks a guarded traversal with initial source `v`,
empty accumulator and fuel `(0,v)`. Let `n` be the right-spine length of
`v`. For projections of the boundary the host walks the ordinary prefix
and reads the terminal numeral directly. Node count would be unsafe
because it includes subtrees that the loop never visits. A zero has
length zero. A constructed pair adds one to its tail's known length,
even when its head is unknown. This handles literal lists without
evaluating their elements.

The initial payload is either `(v,0)` or `((e,v),0)`. The source code
for `v` must match the fuel's tail exactly. As in the
[transfer proof](#shared-potential-for-two-spines), every continuing
trip must leave the actual source tail in the same position. In the
second form the environment `e` is opaque on every trip and may change.
The proof separately runs the body symbolically on the empty source
with an arbitrary accumulator. It requires a stop flag and the
unchanged accumulator paired with zero. The extra fuel node guarantees
this exit runs even when the initial source is empty.

On trip `j`, for `0 <= j < n`, symbolic execution starts with a
nonempty source and the numeral `j`. It must find a positive flag, the
exact source tail and the numeral `j+1`. Prepending zero and applying
digits addition to `(1,j)` both prove this increment. An unknown result
cannot prove it. Induction gives exactly n continuing trips. The guarded
exit must return `(n,0)`. If the next loop uses n as both fuel and source
and the same induction succeeds on its body, it contributes another n
trips. The first bound stands independently if the second proof fails.

For a map, a second check replaces the numeral with an opaque stack.
The new accumulator must be a pair with exactly that stack as its tail.
Its length increases by one regardless of the new head. This check
charges ordinary construction and assumes no digit cost for the stack.
The guarded exit returns the accumulated stack paired with zero.
An unwind using that stack as fuel and source also takes n continuing
trips if it passes either check. Only the numeral proof permits charging
the unwind fuel as compressed. After the final projection the result
has spine length n. This fact travels through pairs and projections to
subsequent traversals. It gives no information about an individual
element. An unrecognized operation discards the fact.

Outside repeats count one unit per instruction, including each
constructor and the projections in the entry and return code. For
each proved loop, charge the terminal test and any mandatory exit
body separately. Each continuing trip pays at least one test, one
fuel tail projection and one pair rebuild. The body charges one for each zero, ordinary
projection and pair construction, except as refined below. A one-shot
loop pays for a test. If the test is provably positive, also charge
the zero flag, pair construction and the known body path. Other opaque
instructions contribute only their minimum unit charge. An identity
is an empty instruction sequence and contributes zero.

For a conditional with an unknown test, recognize the two one-shot
loops emitted by the compiler. With an empty test the first loop keeps
the seed `((0,0),arg)` and the second executes its body. Otherwise the
first executes a body that clears the second loop's fuel. The two tests
and one stop cost at least four units in the first case. Clearing the
fuel costs at least two more in the second. Add the corresponding
branch code to each case and take the smaller coefficient for each
charge. Forget the result. For a nested repeat with known positive
fuel only the first trip is guaranteed.

* Prepending zero to `j` allocates `digits(j+1) >= digits(j)` units.
  Adding one on the left costs at least `1 + 2*digits(j)` including
  work and allocation. At zero the intrinsic costs one.
* A tail projection of a numeral source costs at least
  `max(1,digits(n-j-1))`. The guarded fuel tail is one node longer.
  For an arbitrary source charge only one unit per projection.
* Under the digits model, addition with a nonempty right argument
  costs at least three units for the instruction, spine work and
  fresh result. Division with remainder always builds a result pair
  and costs at least two units including the instruction.

Let `d = digits(n)`. The sum of `digits(j)` over the n trips equals
`n*d + 1 - 2^d` by counting the values at least each power of two.
The same sum holds in reverse for `digits(n-j-1)`. The larger of that
sum and n bounds the total numeral projection charges from below.
This calculation also gives zero for an empty spine. No loop runs to
compute the sum, even for a large compressed numeral.

If the lower bound strictly exceeds the ceiling, the predictor cannot
admit the record. Otherwise an inconclusive upper check still needs
the ordinary predictor. A time limit on prediction covers both checks.

### Storage bounds for one record

The predictor reports `H0 + min(peak, allocation)` for space. With exact
annotations, [`inheritedSpace`](../src/Core/Eval.hs) uses the same fuel
and traversal as the predictor's initial storage calculation. This
reserve is shared across plans. Each ordinary pair occurrence costs one,
and each numeral costs its digit count.

The specialized recurrence evaluates its allocation charge at the same
sizes and width as the time charge. It bounds both published allocation
and the fresh part of published space. As with time, take the minimum
with the corresponding all-inputs upper bound for this plan.

For a lower bound on allocation, count each mandatory pair construction
once. Even a compressed result costs at least one unit. Outside repeats
count both pair branches and every instruction in a sequence. Inside
repeats include the fuel rebuild on continuing trips and the mandatory
work of the exit and branches. No entry instruction is charged again
as part of a trip. For a proved numeral, projecting the tail allocates
its digit count, including zero for an empty tail. The same closed sum
used for time bounds this allocation from below. Ordinary projections
may allocate nothing.

Every such construction has a live result. A guarded traversal gives
a stronger lower bound on peak fresh space. Its accumulator starts empty
and grows by one spine node per continuing trip. The new spine root is
fresh, including when the body pushes by retaining its whole payload,
which was itself built by the entry or the previous iteration. A numeral
increment produces a fresh numeral or returns the freshly constructed
one at zero. Thus at length n the accumulator alone occupies at least
`digits(n)` fresh units. With p ordinary pairs followed by a compressed
tail, `p + digits(n-p) >= digits(n)`. Use the maximum of individual
peaks across traversals. Both predictor peak and allocation cover the
measured fresh peak, so their minimum also covers this lower bound.

### Comparing bounds across plans

For one record, [`decideBounded`](../src/Core/Selection.hs) discards a
plan when any lower bound strictly exceeds its corresponding ceiling.
An upper bound on time sets a threshold for competitors only if the
same plan has upper bounds meeting every requested ceiling. A completed
report can tighten that threshold under the same condition. When time
upper bounds are unavailable, trying the smallest time lower bound
first can expose a feasible plan sooner. That ordering alone never
excludes a candidate. A plan
whose time lower bound strictly exceeds the threshold cannot win.
If all candidates violate ceilings, reject. If one remains and its
upper bounds satisfy every ceiling and any post-selection budget, it
can run immediately.

Without a ceiling, the original report is always eligible and must be
evaluated first. A faster alternative that raises another field is
ineligible and cannot lower the threshold. An excluded plan cannot
dominate the winner because it exceeds a ceiling the winner meets
or has strictly greater time.
The surviving reports are compared in original order, so time ties still
use space, allocation and candidate order. The frontier among survivors
can differ from the full frontier. Requesting all reports disables pruning.

## Composing traversal contracts

With `--contracts`, [lowering](../src/Surface/Lower.hs) retains the
standalone terms of unary recursive machines whose initial fuel is
the argument with one additional node. A single machine may have a
descent and an unwind loop. Both are included in its specialization.
The executable and predictor still use the simplified whole step.

[`inferContract`](../src/Core/Recurrence.hs) runs the recurrence proof
on the standalone instructions with an arbitrary argument. The contract
keeps the model, the entry layout, the remaining code and the summary.
Its constructor is private. A name in the trace identifies the inferred
specialization for the reader and has no role in the proof.

Each line in a contract is `a + bH + cN + dM`, with nonnegative
coefficients. Here `H` bounds the logical height, `N` bounds the outer
spine length and `M` bounds the argument description's magnitude. A
projection can inherit a large `M` even for a short spine. At a boundary
all three can use `L`. For local loop induction the same fresh variable
can cover them. The standalone display also sets all three to a common
upper bound of at least 3 and uses the digit estimate above.

At each potential call, `boundsWith` requires the same model. In the
entry it checks that the same argument code supplies the fuel tail and
payload. Replacing both copies with identity must give the standalone
entry, including the initial frame stack if present. All remaining
contract instructions must match a prefix of the remaining caller code.
This checks the callback and unwind code as well as the recursive descent.
The compiler resumes analysis immediately after that prefix.

By determinism, both argument evaluations produce the same logical value.
The compiler analyzes the argument once, charges it twice and includes
its peak magnitude. It substitutes the three argument bounds into
the contract's result shape, result magnitude, peak and charges. The
substitution preserves upper bounds because all coefficients are
nonnegative. Wide charges retain the factor `B` until the entire caller
has been analyzed. This allows a later call to use an earlier call's
result shape while accounting for the largest intermediate width.
Only the completed step adds the inherited reserve. The printed
standalone formulas are never used as call charges.

If no contract applies or composition is inconclusive, the compiler
can still analyze the whole step. The [tests](../test/Main.hs) compare
composed bounds with the original analysis and published predictors,
including two calls to an imported function and sequential maps. They
check that changing the cost model, unwind code or fuel argument prevents
reuse.

### Persistent summaries

With an explicit `--store DIR`, [`cachedContract`](../src/Core/Recurrence.hs)
uses the canonical standalone Core ID and the cost model under the
`contract/1` version. Only a successful proof on an arbitrary argument
produces a record. It stores the shape, result magnitude, peak, work and
allocation with their free variables intact. The standalone analysis uses
an empty contract environment, so it has no dependencies on other summaries.

On a hit, the compiler recovers the entry and body from the current
specialization and attaches the saved summary. Matching, substitution and
ceiling comparisons proceed as above. The compiler trusts the store writer
to have proved that summary. The checksum binds the payload to its key and
detects accidental corruption. It cannot establish the proof independently.
Changes to instruction selection, pricing, the recurrence proof or the
summary encoding require a new contract version. Predictor generation
has its own version and additionally depends on the report schema.

## Checking a requested ceiling

Let `x = D-2` and `y = L-3`. Both are nonnegative and `x <= y`
because increasing `L` by one adds at most one digit. Rewrite each
formula in nonnegative factors.

```text
a+bD+cL+dLD = (a+2b+3c+6d) + (b+c+5d)*x + (c+2d)*(y-x) + d*x*y
```

Comparing the four coefficients separately suffices. For formulas
with only a constant and a `D` term, this checks exactly the value at
`D = 2` and the slope. For space the same `H0` occurs
on both sides. The compiler requires every requested inequality to hold
for a single plan. A conservative upper bound can miss a valid ceiling.

The [tests](../test/Main.hs) compare these formulas with the published
reports under both models, including compressed and ordinary trees,
conditional control flow, bounded repetition, arithmetic, large numerals
and input-sized traversals before and after map fusion. The
[CLI tests](../test/cli/Main.hs) also exercise a ceiling that passes
at small widths but grows too slowly.
