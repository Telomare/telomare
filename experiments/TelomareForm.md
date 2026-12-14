# Can Telomare's Form replace Term?

Historical comparison against `6c65588`. The [follow-up experiment](IterControl.md)
led to counted Iter with derived branching and early exit in [§3](../spec.txt).

Keep input-fuelled `Repeat`. Adopt the branch's explicit conditional first,
and use its nine forms as a portable subset if there is a consumer for it.
The distinction matters even for addition.

Compared newlang at `6c65588` with the
[Telomare laws branch at 5eed6ad](https://github.com/hhefesto/stand-in-language/tree/5eed6ad657b25d448cc71d935ddfb0852f964a65).
[Spec.bend](https://github.com/hhefesto/stand-in-language/blob/5eed6ad657b25d448cc71d935ddfb0852f964a65/Spec.bend)
defines a minimum set of expressible functions. Its
[laws](https://github.com/hhefesto/stand-in-language/blob/5eed6ad657b25d448cc71d935ddfb0852f964a65/LAWS.bend)
allow a richer implementation. Supporting the floor's values is only one
of those laws.

## Embedding the floor

Atom and pair have exactly newlang's tree semantics, including projections
of the atom. Translate the children first.

| Form | Existing Term or builder |
| --- | --- |
| Same, Drop, Left, Right | Id, Zero, Fst, Snd |
| Both, Then | Pair, Comp |
| If t p q | cond t q p (pair selects p) |
| Twice p | Comp p p, or Pair (natT 2) Id >>> Repeat (go p) |
| Call n | Resolve in the enclosing F, falling back to Zero |

Compile definitions oldest first. A definition sees only the older suffix,
with index zero naming the nearest older definition. A call shares code,
never a result across different inputs. Existing .core abbreviations already
give acyclic naming. Keep rejecting misspelled names there. Only the floor
adapter needs the out-of-range rule.

## Why the converse fails

Let height count pairs along the longest path. Every fixed floor function
has a constant C such that height(output) <= height(input) + C.
Inline the finite acyclic definitions for this argument. Same, Drop and
projections need zero. Both needs one plus the larger child constant,
Then adds constants, If takes the larger arm constant, and Twice doubles
its child's constant. The test result never becomes the branch input.

On (nat n, nat n), [addT](../src/Core/Library.hs) maps height n+1 to
height 2n. Choose n > C+1. Even enormous nested doublings cannot implement
this one term on all inputs. Compressed numerals change storage alone.
The same obstacle affects [recursive lowering](../src/Surface/Lower.hs)
and the loops in [cost generation](../src/Core/CostProgram.hs).

A restricted export works when each loop has a proved uniform fuel ceiling
for the target input domain. Schedule 2^k guarded steps covering that
ceiling. Each step preserves an exhausted (fuel,state), otherwise runs h
on state once and keeps the remaining fuel only for a nonzero flag.
Extract the final state. The remaining guards still run after early exit.
A ceiling chosen per input would require host specialization. Silently
capping arbitrary inputs would violate spec §8.5.

## Experiment

Run `runghc -XGHC2021 -Wall -isrc experiments/TelomareForm.hs`.
The [experiment](TelomareForm.hs) compares a Haskell transcription of
the floor semantics with both translations evaluated by Core.Eval.eval.
All 1,365 programs agreed on all 65 trees through five pairs, including
relative and missing calls. The bounded reverse construction agreed with
Repeat in 64,675 cases over five bodies, four ceilings and small fuel/state
trees. These checks exercise values only. They do not run Bend or establish
the Telomare laws.

Nested Twice around swap on numeral 1 gave the following results.
Sizes count expanded Term constructors before canonicalization. Time and
peak space are newlang Reference units from Core.Cost.measure.

| Nesting | Inline size | Time | Peak | Two-trip loop size | Time | Peak |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 3 | 3 | 1 | 3 | 3 | 1 |
| 4 | 63 | 48 | 1 | 55 | 408 | 14 |
| 8 | 1,023 | 768 | 1 | 107 | 6,888 | 26 |
| 12 | 16,383 | 12,288 | 1 | 159 | 110,568 | 38 |

This cheap body exposes loop overhead. The numbers say nothing about
wall time, arena performance or serialized DAG size. For large definitions,
[linked execution](https://github.com/hhefesto/stand-in-language/blob/5eed6ad657b25d448cc71d935ddfb0852f964a65/impl/Link.bend)
is worth exploring. Core.Text interns nodes after descending into children,
and Core.Library flattens composition. Sharing Haskell pointers alone
doesn't bound those traversals by the number of distinct nodes.

## First integration

1. Preserve Core.Build.IfZ through to the arena graph as Choose. Today
   [compileE](../src/Core/Build.hs) expands it into two loops and
   [Graph.pipeline](../arena/Backend/Arena/Graph.hs) recognizes the exact
   expansion. Keep that recognizer for saved legacy terms. Compare direct
   and legacy paths on arbitrary trees, including zero and non-numeral guards.
2. Initially expand the explicit branch at the existing reference and file
   boundaries so old costs and .core readers still work. Check both cost
   models, predictor bounds, intrinsic recognition and saved-step parity.
   A primitive with cheaper charges would need new §6 rules, demand transfer,
   predictor cases and corresponding proof updates.
3. For a static subset, try the branch's
   [weighted projection analysis](https://github.com/hhefesto/stand-in-language/blob/5eed6ad657b25d448cc71d935ddfb0852f964a65/impl/Telomare.bend)
   alongside Core.Demand. It bounds logical output pairs by input size
   times maximum multiplicity plus new pairs. Distinguishing disjoint
   projections can avoid charging twice for the input to Both Left Right.
   Restrict the first trial to loop-free code and compare bound tightness
   and prediction cost. Logical pairs alone do not model shared heap cells,
   numeral digits or arena scratch. Telomare's size-only bounds and form
   step counts cannot directly replace newlang's boundary cost programs.
