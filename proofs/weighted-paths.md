# Weighted input paths

[Core.Growth](../src/Core/Growth.hs) adapts Telomare's
[weighted masks](https://github.com/hhefesto/stand-in-language/blob/5eed6ad657b25d448cc71d935ddfb0852f964a65/impl/Telomare.bend#L165)
to the seven-constructor grammar. It counts logical pair occurrences.
A compressed numeral n has n such occurrences. Physical sharing, peak
live space and evaluation work require separate analyses.

## Certificate

A mask gives a natural weight to every finite left/right path. Uniform k
covers all positions with k. Split k l r assigns k to the root and uses
l and r below it. Let W(m,x) sum the weights at pair positions of x.
Zero contributes nothing. For a uniform mask the sum is k times nodeCount x.

For any output mask d, a successful pull through f returns (m,g) satisfying

    W(d, eval f x) ≤ W(m,x) + g

for every x. Starting with uniform one bounds result size. For a certificate b,
`nodeBound b x` evaluates the right side. A coarser bound is
`maxWeight (weights b) * nodeCount x + gain b`.

* Identity preserves the mask. Zero needs nothing. A projection places
  the requested weights under its child and assigns zero elsewhere.
* Pair construction charges the requested root weight as gain and pulls
  each child mask through its producer. The input masks and gains add.
* Composition pulls the second term first, uses the resulting mask for
  the first term and adds gains. Thus a discarded copy costs no output
  size, even when its computation was expensive.
* For IfZero only one arm supplies the result. Pointwise maximum bounds
  both masks and maximum bounds both gains. The predicate has no direct
  contribution. The same observation applies to the flag of Repeat.
* For Iter pull uniform one through the body. For Repeat request only
  the payload. When the maximum weight is at most one, one step adds
  at most g pairs to the state. After t trips, size is at most seed
  size plus t × g by induction. Since t is at most the fuel's right
  spine length, its logical size suffices. Multiply both contributions
  by the maximum requested output weight. This also covers zero fuel,
  early stop and fuel with nonzero heads. If the step fails this test,
  analysis returns Nothing unless the output is unused. Failure gives
  no conclusion about actual growth.

For example, swap has maximum weight one and gain one. Pair Id Id has
weight two and gain one. Iter swap therefore has a linear certificate
whereas Iter (Pair Id Id) does not.

## Inductive stream contracts

Fix limits S and I on the logical node counts of state and input.
[`successorBound`](../src/Core/Growth.hs) requests weight one under the
left child of the result and zero everywhere else. This counts exactly
the successor, including when the result is a compressed numeral.
At a pair it adds the requested root weight and the two child bounds.
At a conditional it takes the maximum of the two arm bounds. Evaluating
these bounds separately lets a choice between saving the state and
saving the input cost at most `max(S,I)` nodes.

For a remaining term use the pull rule above. If the resulting input
mask is m and the gain is g, split m at the three enclosing pairs of
`((|s|,|i|),(s,i))`. Let k be the sum of the three root weights and
let a, b, c, d be the maximum weights within the four fields in order.
Both s and the numeral |s| have at most S logical nodes. The analogous
claim holds for i and I. Hence the requested count is at most

    g + k + (a+c)·S + (b+d)·I.

[`certifyStream`](../src/Core/Selection.hs) requires the final successor
bound to be at most S. State zero satisfies this invariant. Every step
on an input within I preserves it, so induction on the number of records
covers any finite prefix of the stream.

The [whole-step resource estimates](symbolic-bounds.md#time-bounds-for-one-record)
cover the same domain. Each formula uses nonnegative coefficients,
addition, multiplication and digit counts on naturals. All are monotone
in both sizes, as is the pointwise minimum of two valid estimates.
Evaluating at S and I therefore bounds the report for every smaller
boundary. The compressed storage of a data tree is at most its logical
node count because `digits(n) <= n`. Charging both size numerals at
their digit counts and one unit per enclosing pair gives an inherited
reserve of `S + I + digits(S) + digits(I) + 3`. Add it once to fresh
space. This calculation includes the work and storage of producing
the output even when the successor proof ignored that field.

### A predicate on saved states

With a named predicate Q, [the verifier](../src/Surface/Prove.hs) proves
closure of the conjunction `Q(s) && |s| <= S`. Both the predicate and step
pass the ordinary totality checks independently. Symbolic execution uses
their erased programs. The predicate receives only the raw state. A
separate run establishes Q(0).

For preservation, start with arbitrary trees s and i and natural size
variables bounded by S and I. Assume Q(s). Evaluate the step and apply Q
to its first projection. Each split keeps the guard facts for its path.
In particular, a successful prelude `Nat` test identifies a numeral, so
its length is also its node count. Folded calls are local to their program
because predicate and step can assign the same instance number to
different functions.

Use the same [boundary size rules](obligations.md#boundary-sizes) as
the ordinary step proof. Observe both counts at entry because the
limits constrain them even when the step ignores the size arguments.
Each split refines the measured tree's count. The successor reuses
the counts of its shared subtrees, adding each occurrence separately.
These constraints include every concrete execution on the path.
On each feasible path, prove Q of the
successor and prove that its count is at most S. Exhausting the symbolic
execution budget fails certification.

Induction then proceeds as above. Equivalent plans return the same tree,
so the proof transfers to each checked rewrite. Resource analysis still
prices each plan separately over the entire size range.

## Compiler use and checks

[Surface.Termination](../src/Surface/Termination.hs) uses the mask operations
on IR paths to establish [disjoint structural calls](termination-and-fuel.md).
It does not assume that an arbitrary core certificate proves termination.
For structural disjointness all positions matter, even a zero leaf whose
logical size is zero. A subtree mask marks the root and every descendant.

The [Bend law](bend/LAWS.bend) covers pointwise merging before uniform
compression. The Haskell implementation also skips zero operands and
collapses uniformly weighted nodes. These identities preserve all path
weights. The certificate argument above and the translation from surface
IR remain paper arguments.

The Cabal tests check successful certificates against evaluated named and
generated terms. On the [branch fixture](../test/cases/ok_weighted_paths.surface)
the compiler at 5907e11 used exponential fuel and generated 688 term nodes.
Weighted paths give linear fuel and 576 nodes. On the [reconstructed
pair](../test/cases/ok_weighted_pair.surface) the term shrank from 567 nodes
to 515. The [overlap fixture](../test/cases/ok_weighted_overlap.surface)
exercises both the fallback and unequal disjoint depths. These are term
sizes for specific fixtures, with no general runtime guarantee.
