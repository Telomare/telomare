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

## Compiler use and checks

[Surface.Lower](../src/Surface/Lower.hs) uses the mask operations directly
on IR paths for [structural fuel and size companions](termination-and-fuel.md).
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
