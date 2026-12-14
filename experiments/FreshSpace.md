# Bounding fresh storage inside a step

Run `runghc -Wall -isrc experiments/FreshSpace.hs`. This is an experiment for
the reference machine. It leaves the generated cost program unchanged.

## Invariant

Mark cells present at entry as inherited. For a value x let F(x) bound
the total size of distinct step-fresh cells reachable from x. The input
has F = 0. A call returns a described result, a peak P covering its input,
current value and internal frames, and cumulative allocation A. Enclosing
frames are handled by the caller. Adding H from section 8.9 once suffices.

Every live cell local to a call is reachable from its input at entry or
allocated during the call. No primitive can fetch a hidden caller root.
Consequently F(input) + A caps the local peak even if frame bounds overlap.
A is local to the call while freshness is always relative to step entry.

## Structural argument

* Identity transfers its description. Zero drops it. Both include input in P.
* Projections select a field description or inherit the whole parent's cap.
  Reachability of a field is a subset of the parent's, except when taking
  a numeral tail creates a new numeral. Charge that cell by its digit count.
* Composition threads descriptions, adds allocations and takes maximum peak.
* Pairing on x retains x during f, then y = f(x) during g. For w = g(x),
  the ordinary pair result has cap
  `1 + min(F(y) + F(w), F(x) + A(f) + A(g))`.
  The first sum covers the two children separately. The second covers their
  union because both computations draw from the same input and fresh
  allocations. A canonical numeral instead occupies just its new digit count.
  While f runs, cap F(x) + P(f) by F(x) + A(f). While g runs, cap
  F(y) + P(g) by F(x) + A(f) + A(g). Take the maximum of these two bounds
  and the result cap. In particular, duplicating a nonzero
  value adds just one unit to its cap.
* Repeat retains fuel while the body runs. Include the frame, the result
  split, the fuel tail, and the rebuilt loop input, including any numeral
  allocations. Apply the same union argument to the new input. Only on
  continuation, truncate field descriptions to a static mask. This forgets detail
  without changing any retained root cap. The invariant therefore holds at
  the next test by induction. A zero flag skips the tail and rebuild.

## What to retain across iterations

Keep field descriptions through straight-line code. Truncate only when
returning to the head of a loop. Depth counts from (fuel, state). A loop
that replaces the first two elements and preserves the remaining suffix
needs the path snd/snd/snd. With depth two the suffix inherits a cap
that includes the discarded second element. That overestimate accumulates.

At 64 iterations the reference fresh peak was 7, the depth-two bound 132,
the depth-three bound 7 and total allocation 448.

## Limits

The oracle uses allocation IDs only in Core.Cost.measureFresh. The predictor
inspects Haskell's numeral representation directly and follows actual control
flow. Core terms cannot directly observe that representation. A core
translation needs conservative numeral metadata and a separate runtime
analysis. No constant bound on total step space follows from constant
additional working storage. The measurements exclude inherited cells,
including the list used as fuel. The prototype checks finite examples,
and does not establish a general loop invariant automatically.

## Demand analysis

A mask is a binary tree describing where the predictor remembers caps.
A leaf remembers the root cap. A fork also stores the two children's
descriptions. Merge takes the union of the requested paths. Missing
information always falls back to an ancestor cap, even when the mask
asks for more. Slots count possible cap fields, excluding logical values
and other counters. They are not measurements of Haskell heap usage.

The function `need t out` works backwards. Projections prefix a path, a pair
splits the output mask and merges its two input demands, and composition
passes the second demand through the first term. Identity preserves demand
and zero discards it. For a nested repeat, merge the demands for zero and
one trip. This includes both alternatives of the derived conditional, whose
two loops each run at most once. It is a heuristic for longer nested loops.

For a body h define pull(m) = need h (Fork Leaf m). The left field is the
flag and the right field is the next state. Direct starts with pull(Leaf).
Feedback repeatedly merges m with pull(m). This follows a demand to the field
that supplies it on the preceding iteration. The final loop mask adds one
fork for (fuel, state), with just a leaf for fuel.

An unbounded chain of snd projections would keep growing. Stop before the
next merge would exceed twice the number of forks in the direct state mask.
This experimental choice bounds the retained state mask, not intermediate
analysis work. Every accepted growth adds a fork, so selection terminates.
A cutoff loses precision only. The proof for truncation above applies to
any mask. No claim of minimality or complete demand discovery is required.

### Results at 64 iterations

| Loop | Measured fresh peak | Fixed depth 3 | Direct | Feedback | Feedback slots |
| --- | ---: | ---: | ---: | ---: | ---: |
| Replace first two elements | 7 | 7 | 7 | 7 | 7 |
| Replace first eight | 25 | 774 | 25 | 25 | 19 |
| Replace first eight inside cond | 25 | 776 | 26 | 26 | 19 |
| (a,b) becomes (b, (1, snd a)) | 7 | 8 | 131 | 8 | 9 |
| Follow snd | 2 | 2 | 2 | 2 | 7 |

The rotating example reads the left tail, but the right tail will become
the left tail on the next iteration. Feedback preserves both. For eight
replacements the suffix is nine projections from the loop input. A full
depth-nine mask has 1,023 slots, though many can be absent dynamically.
The sparse mask uses 19. The fixed-depth baselines and both demand policies
are checked against the same 4,032 cases, plus the named experiments.

The next test for this design is a core-expressible bound on opaque numeral
splits. In particular, the cost program cannot query whether the reference
backend compressed an arbitrary subtree into a numeral.

## Recursive demand experiment

A recursive mask needs a numerical invariant. Expanding a cyclic mask
literally would reproduce metadata for the entire input. Instead give each
forgotten subtree a summary for the regular path family `snd* ; fst`.
This experiment specializes the design to right spines. It does not infer
arbitrary regular path families.

At a finite mask boundary the policies differ as follows.

* Feedback forgets all children and uses the parent's cap for projections.
* Descend keeps one cap F. Define pred(F) = max(0,F-1). An existing child of
  an ordinary pair has cap pred(F). If the pair is inherited, its descendants
  are inherited. Otherwise the root itself costs one fresh unit and cannot
  be reachable from either child. This is a reachability bound only. The
  parent may still be live through another root.
* Spine keeps F and a second counter H bounding the fresh storage of **each**
  left child along the physical right spine. DirectSpine uses this same
  summary with direct masks instead of feedback masks.

For an ordinary pair (l,r), H = max(F(l), H(r)), capped by pred(F).
A previously summarized tail supplies its saved H. Unknown tails use
pred(F), and numerals use zero. The fold visits only retained descriptions.
For a summarized ordinary pair, fst returns a descending cap H. On snd,
set F' = pred(F) and H' = min(H, pred(F')). The tail's head set is a
subset of the parent's, so induction establishes the same invariant after
arbitrarily many projections. Zero has cap zero. A compressed numeral's snd
allocates its own digit-priced tail when nonzero, outside this rule.

This is a finite interpretation of a recursive demand. The head bound does
not recur inside the selected head. Each summarized frontier value uses at
most one extra numerical counter. A mask with k forks has k+1 leaves and
2k+1 nodes, so a fully populated mask with summarized leaves uses at most
3k+2 counters. A missing internal node may collapse to a summarized leaf.
This counts abstract fields only, excluding logical values, counter widths,
other operational counters and Haskell evaluation overhead. The compiler
heuristic still limits expansion of the finite feedback prefix.

### Stress tests

The step constructs a list, reverses it or extracts its last element, then
keeps the result live while building a scratch list. Figures cover all
three phases at n = 128. All policies use the tightened phase-local pairing
rule above. The fresh peak excludes the inherited input and fuel.

| Case | Measured | Feedback | Descend | Spine |
| --- | ---: | ---: | ---: | ---: |
| Reverse inherited elements | 386 | 769 | 767 | 386 |
| Reverse separately allocated ones | 514 | 1025 | 1025 | 514 |
| Last separately allocated one | 259 | 386 | 344 | 259 |
| Reverse one shared fresh pair repeated throughout | 389 | 1031 | 1031 | 1025 |
| Reverse one fresh pair and otherwise reconstructed numerals | 643 | 1283 | 1283 | 1025 |
| Traverse a compressed zero spine | 258 | 258 | 258 | 258 |

The reconstructed-numeral case uses a conditional to construct the list, so its allocation
and peak include the conditional's intermediate values. The maximum H loses
frequency and sharing information. It cannot distinguish one outlier from
many or show that all heads refer to one fresh object. A separate limit
appears on rotation at 64 iterations. DirectSpine predicts 69, Spine with
feedback predicts 8, and the measured peak is 7. Keep the finite feedback
prefix for movement between fields.

The suite checks the same 4,032 loop cases under eight policies. The named
stress tests compare against the fresh-cell oracle, including regressions
for precision on uniform lists. These measurements do not establish
tightness generally or prove the runtime of a generated core translation.

## Collective storage experiment

For a value x, let E(x) be the set of step-fresh cells reachable from
any head along its physical right spine. Let B(x) count the fresh cells
on the spine itself, by storage size, including a terminal numeral. The
predictor keeps four upper bounds per summarized list.

* F covers all reachable fresh cells.
* H covers any one head.
* U covers the size of the union E(x), counting each cell once.
* B covers spine storage.

The sets for U and B can overlap. In (t,t) the head itself is also the
tail. Consequently neither component can be obtained by subtracting the
other from F. Instead tighten F by min(F, U+B), and H by min(H,U).

For an ordinary pair (l,r) use U <= F(l)+U(r) as a bound on the union
and B <= 1+B(r) on the spine. Cap these estimates by pred(F) and F
respectively. The tail's element set is a subset of the parent's. For an
ordinary projection onto that tail, retain U, decrement B with saturation
and apply the existing F and H caps. A numeral has U=0 and B bounded by
F. A split that makes a new numeral accounts for its new storage separately.

### Why a relation between values matters

Separate applies those rules independently. Collective also recognizes
two core loop bodies, writing each transition as a change to (x,acc).
Here the colon denotes cons. Each rule keeps one constant C per active
recognized loop. No runtime equality or cell identifiers enter the predictor.

* Stable source (x,acc) -> (x,x:acc). Choose C = F(x0)+U(acc0).
  Every element is either from the initial accumulator or the unchanged
  source. The state is bounded by 1+B(acc)+C.
* Moving source (xs,acc) -> (tail xs,head xs:acc). Choose
  C = U(xs0)+U(acc0). The union of the current source and accumulator
  elements remains a subset of the initial union. The state is bounded
  by 1+B(xs)+B(acc)+C.

These formulas tighten existing bounds by taking the minimum. The extra
unit is the ordinary state pair. If the state compresses to a numeral,
use the usual numeral rule. Its components have only zero heads. The
invariant is about represented cells, so newly allocated element copies
would require a different rule. Unrecognized terms use Separate. A flag,
loop fuel and intermediate values remain charged by the ordinary rules.

### Comparison at 128 iterations

All phases, including final scratch construction, count toward fresh peak.
ProducerOnly recognizes Stable, TransferOnly recognizes Moving. Both also
use the Separate accounting rules. Separate matches Spine on these cases.

| Reversed elements | Actual | Separate | ProducerOnly | TransferOnly | Collective |
| --- | ---: | ---: | ---: | ---: | ---: |
| One fresh pair shared throughout | 389 | 1025 | 775 | 773 | 389 |
| One fresh pair, rest inherited pairs | 389 | 775 | 775 | 389 | 389 |
| Equal fresh pairs allocated separately | 770 | 1025 | 1025 | 1025 | 1025 |
| One fresh pair, rest reconstructed numerals | 643 | 1025 | 1025 | 771 | 771 |

Correction to the earlier mixed test: returning inherited numeral 3 via
the nonzero branch of cond constructs (0,3), represented by numeral 4.
The following split recreates 3 in a fresh cell. The original case is
retained as reverseRebuilt. The new reverseMixed uses an ordinary inherited
pair (1,1), structurally equal to the fresh pair.

A separate regression constructs two equal lists of 32 pairs and checks
(U,B) = (3,32) for one shared pair versus (96,32) for separate allocations.
Each pair holds two separately created one-digit numerals. The test suite
checks 4,032 cases under 12 policies and 352 extra cases for the recognized
bodies, including nonempty accumulators, overlapping subtrees, compressed
numerals and zero fuel. The checks compare execution results and peaks,
not every intermediate union. No general source inference or translation
to core cost programs is implemented here.

## Inferring the collective invariant

The Inferred policy runs a symbolic analysis of the core body. It never
consults the two body matchers used by Collective. Both policies reuse the
same synchronized evaluator and ordinary per-list bounds. The analysis
tries right-associated tuples of two through four fields, taking the first
successful layout. This is a search limit for the experiment. A field is
defined by total projections even if the input is zero or a numeral.

### What the facts mean

For an invocation of a loop body, associate Whole i with all storage in
the current field i and Elements i with the union of its head storage.
For a projected tuple these are upper covers. New marks a possible escape
from the initial group. Multiple occurrences of New never justify counting
an allocation only once.

For every abstract value, record possible origins for the entire value
and its element union. Optional children preserve projection precision.
A three-way zero test records definitely zero, definitely nonzero or unknown.

* Identity transfers facts. Zero has no origins.
* Pairing introduces New for the root. Its elements come from the left
  value's whole set and the right value's elements.
* First selects a known field or draws from the element set. Second draws
  its elements from the tail and may introduce New for the whole value
  because splitting a numeral can allocate. A known nonzero left field
  rules out this representation.
* Composition propagates facts forward. For adjacent one-shot loops, keep
  both alternatives separate until the next test consumes the flag. This
  preserves the correlation used in the core encoding of cond.
* Nested repeat joins zero iterations with the post-body state until the
  facts stabilize. The join unions origins, forgets conflicting zero facts
  and retains only a common field prefix. Exhaustion can rebuild a numeral
  state, so the whole result may be New. A body with a syntactically zero
  flag needs at most one iteration.

For a fixed candidate the origin alphabet has 2n+1 entries. At a nested
loop head the retained shape can only shrink from the entry shape. On
surviving nodes sets can only grow and zero facts can only lose precision.
Thus each closure terminates. Nested analysis calls recurse on strict
subterms. This gives finiteness, not a practical compile-time bound.

### Closing the group

Initially cover the elements of every field. Inspect the origins required
by those same outputs after the body. If Whole i is required, add the
whole of field i to the invariant and recheck the postcondition including
that field. At most n additions are possible. Reject the layout if any
required set includes New. This is a failed optimization, never a compile
error. For example, (x,acc) -> (1,x:acc) draws an initial element from x,
but the second check sees that the next x is a fresh numeral.

At closure, every covered output cell comes from the covered input union.
Induction on iterations therefore allows one constant cap, the sum of the
initial F bounds for whole fields and U bounds for all other fields.
When the state description exposes the tuple, add the ordinary tuple
cells and the spines of the remaining fields to that cap. Take the minimum
with the ordinary bounds. If the shape is unavailable use the ordinary
result. Loop control and intermediate allocations are still charged.

### Checks and results

All 4,032 general cases pass under 13 policies. The 352 targeted cases run
under both Collective and Inferred. The new suite checks expected plans on
15 bodies, including tests with mixed zero/nonzero heads, nonempty and
overlapping fields, zero fuel, and early exit. On the 64-unit fuel input
the measured fresh peak and predicted peaks include the creation of the
shared source list. The manual comparator recognizes its producer.

| Body | Measured | Handwritten | Inferred |
| --- | ---: | ---: | ---: |
| Reverse | 70 | 72 | 72 |
| Two swaps before reverse body | 70 | 259 | 74 |
| Prepend the same head twice | 134 | 262 | 136 |
| Keep nonzero heads | 72 | 263 | 76 |
| Partition by zero | 73 | 264 | 77 |
| Copy to two lists | 135 | 326 | 138 |
| Copy to three lists | 200 | 454 | 204 |

The five fallback tests insert a new pair, project a potentially compressed
tail as an element, conditionally allocate an element, replace the source
before reusing it, or pass a head through a nested repeat that may recreate
its numeral root. Some safe programs will also trigger fallback. The tests
check plan selection, values and upper bounds on peak space. They do not
inspect every intermediate set of physical cell identities or constitute
a formal proof. No production compiler changes are part of this experiment.
