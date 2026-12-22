# Soundness of resource prediction

This is a paper proof of the translation rules for the two current abstract
machines. It also records how those rules correspond to the compiler. The
implementation correspondence is an audit with executable checks. No proof
assistant has verified the Haskell source.

The [Bend model](bend/README.md) now checks the two-head pricing and
additive time and allocation bounds under a local width invariant. It also
checks the charge recurrence for loops. Width propagation in the generated
predictor and the live-space arguments below remain paper proofs.

## 1. Claim and scope

Fix a finite core step, the Reference or Digits model, and either published
schema. Supply the very same step and model to execution and prediction.
For every finite boundary `x = ((|s|,|i|),(s,i))` with exact sizes, and
**every** permitted initial graph representing x, the generated report
terminates and satisfies

    measured work             ≤ time
    peak live storage         ≤ space
    cumulative new cell sizes ≤ allocation    when requested.

The claim is about the selected core step. A source-level change that
preserves its answer can change its cost. Generate bounds after selecting
the step and before any execution rewrite whose cost has not been covered.
For Digits the intrinsic prices and atomic transitions are those in
[`Core.Cost`](../src/Core/Cost.hs). No comparison between the models is
needed. In particular, a bound for one model does not prove the other.

Assume finite immutable acyclic heaps, canonical numeral compression,
unbounded naturals and an inexhaustible supply of distinct allocation
identities. Model space counts the roots at the states of §§6.1–6.5 and
the Digits machine. Intrinsics expose their input and output states.
All cells they create count towards allocation. Charging simultaneous
temporaries inside a native routine would require another local peak rule.
Physical conformance (§15.1), host resources used by prediction, validity
of arbitrary user-supplied report files, and correctness of surface lowering
are separate obligations. Machine tests require that the interpreter's
finite identity counter does not wrap.

## 2. What a description must guarantee

Use a fixed cut at step entry. Cells present then are inherited. All later
identities are fresh. Let |S| denote the sum of cell sizes over distinct
identities in a set S. A pair weighs one and a numeral n weighs digits(n).
Zero has no cell. Use the following sets for a root v.

* R(v) contains the fresh cells reachable from v.
* E(v) is the union of R(a) over the heads a encountered down the right
  spine. A terminal numeral contributes only zero heads.
* S(v) contains the fresh ordinary spine cells and any fresh terminal
  numeral cell.

Then R(v) = E(v) ∪ S(v), even when the sets overlap. For a fresh pair
(t,t) with fresh nonzero t, the root of t is both under a head and on the
spine. We can add upper bounds for a union, but subtracting one summand
need not bound the other.

Write **D covers v** when all of the following hold.

1. The description stores the exact logical tree denoted by v.
2. M bounds the right-spine length of *every* logical subtree, including
   subtrees of numerals. The threshold satisfies M < T = 2^d.
3. F ≥ |R(v)|, U ≥ |E(v)|, B ≥ |S(v)|, and H ≥ |R(a)| for **each** head a.
   These are independent upper bounds. They can be loose.
4. Optional child descriptions recursively cover the actual children
   of an ordinary pair. For a compressed numeral n > 0 they cover zero
   and a logical n−1 with zero fresh footprint. This last child is a
   mathematical witness, as if inherited. It is never a pointer the
   machine promises to return. Zero needs no children.

For field reasoning below, define **views** by taking these same children,
padding zero with two zero views. A numeral's right view carries no fresh
identity. Reading a view makes no allocation. Operational `snd` may do so.

The witness is justified by weakening. Any description covering a numeral
also covers that same numeral treated as inherited. Its root costs can
only decrease, its logical fields are unchanged, and child validity for
numerals already uses the witness. This observation is needed when a
constructor discards the physical children during compression.

For example, start with inherited numeral 7. Constructing (0,7) creates
one numeral 8 and may store a right description with F = B = 0.
Projecting its tail creates a new numeral 7 of size 3. The returned
description must now have F and B at least 3. Merely reusing the stored
description would violate the relation despite returning the right tree.

### Local simulation and the frame rule

Suppose D covers v. Run a selected fragment on v. The translation produces
(D', t, P, A). The induction claim is that D' covers the actual result,
time and allocation are at most t and A, and the largest fresh footprint
of the current root together with frames **inside** this call is at most
P. Include the input and result. This is a claim for any pre-existing
fresh input, including one shared with enclosing frames.

The machine only reads its input and cells it builds. It does not inspect
outer frames. At every local state its reachable fresh cells lie in R(v)
union the allocations so far. This follows immediately for projections,
and allocating a cell only adds an identity pointing into the available
set. Sequencing, saving a local root, and restoring one preserve containment.
Therefore F(v)+A bounds the local peak independently of P.

If outer frames retain a set O of fresh cells, adding |O| to P suffices
by union subadditivity. If O includes R(v), the increment above |O| is
at most both P and A. In particular keeping v itself gives the tighter
bound F(v)+min(P,A). The cut never moves on subterm entry. No rule needs
to decide that an identity was freed.

## 3. Representation lemmas

These establish preservation by the helpers in
[`Core.CostProgram`](../src/Core/CostProgram.hs). Here pred means truncated
subtraction by one.

**Width and pricing.** A projection only removes context. A pair's largest
spine is bounded by max(Ma,1+Mb). With T the larger child threshold,
this maximum is at most T. One doubling when equality is reached restores
the strict inequality. The digit count for a nonzero numeral is at most d.
The prefix rule rules out a numeral only upon seeing a nonzero head,
or returns zero for zero. It prices 1 and 2 exactly and otherwise uses d.
Thus q covers any possible numeral cost. The scan variant visits the
spine, counting zero heads and maintaining the same threshold, and can
select the exact case. The bound L+k on width growth in B.2 concerns
reference pair construction. Digits operations that can grow a spine by
more than one establish new widths separately.

**Construction.** Let D0 bound |R(a) ∪ R(b)|. For an ordinary result,
the new root is disjoint from both children. Hence

    |R(result)| ≤ 1 + min(D0, Fa+Fb)
    |E(result)| ≤ Fa+Ub
    maximum head footprint ≤ max(Fa,Hb)
    |S(result)| ≤ 1+Bb.

The root is absent from E, so pred(F) also bounds its size. For a
compressed result, E is empty and both R and S cost at most q. Taking
the maxima of the two cases, then capping U by pred(F), H by U and B
by F is safe. Creation costs at most max(1,q) in both time and allocation.
Child validity follows from the actual pointers or numeral weakening.

**Projection.** A stored ordinary child already satisfies the relation.
For a missing first child, H bounds all four quantities since every
reachable subset of that head costs at most H. Zero can use the empty
description. For the physical right child of an ordinary pair, the fresh
parent is unreachable from the child by acyclicity. Removing it saves
one from both the full and spine sets. If the parent is inherited all
descendants are inherited, so the same truncated inequalities hold.
Consequently B' = pred(B) and F' = min(pred(F),B'+U) suffice. The child's
head union lies in the original union. It also excludes the child's own
root when fresh, and is empty if inherited. This justifies
U' = min(U,pred(F')) and H' = min(H,U').

For an actual numeral split with nonzero tail, start from the right view.
With no stored child this view has zero fresh footprint, so any nonnegative
fallback caps suffice. A new tail adds only its numeral root and has empty
head union. Raising F and B to at least q(tail) restores coverage. The
guard tests for zero head and nonzero tail, so it never misses such an
allocation. A false positive on an ordinary pair only raises bounds.
An explicit tail costs at most max(1,k) and an internal split at most k,
where k is this guarded charge. A first projection never allocates.

**Trimming.** By induction on a mask, `trimD` preserves every retained
field and only removes child information. Missing children are permitted
by the relation. The fallback lemmas apply any number of times. Therefore
the accuracy of backward demand propagation affects precision alone.
Its feedback iteration terminates because each strict extension adds a
fork within a finite slot budget.

## 4. Structural induction

Prove the local claim by induction on the selected term, using the
intrinsic lemma of §5 and the group lemma of §6. For repeat use an inner
induction on the remaining fuel spine. When symbols like Fx appear below,
they refer to input or output description fields.

* Identity preserves D and takes no work. Zero returns the empty description
  at unit cost. Both include Fx in the peak. First projection takes one
  unit and its result is a subset of the input. Second projection uses
  §3 and the maximum of the input and output footprints.
* In a sequence the first output satisfies the second precondition.
  No intermediate result is retained by the sequence itself. Add time and
  allocation, take the maximum of the two peaks.
* For a pair of calls f and g on x with results y and w, let
  D0 = Fx+Af+Ag. The first phase retains x and costs at most
  Fx+min(Pf,Af) in peak space by the frame rule. The second retains y
  and has peak at most both Fy+Pg and D0. The latter includes all
  allocations of both calls, hence also covers the union of the operands
  for construction. The resulting z needs at most Fz after construction.
  Take the maximum of those three bounds. Both calls and construction
  contribute additively to time and allocation. The machine has no
  separate state keeping discarded operands alongside the new result.
* Repeat starts at cur = x with peak Fx and zero time and allocation.
  The accumulator covers all completed work, all earlier peaks and the
  current root. Split into n and s. Charge one test, charge the split,
  and include Fn+Fs. If n is zero return s. Otherwise run the body on s
  retaining n, so Fn+Pbody suffices. Split its result into flag and u.
  Charge the split, apply the valid group refinement if available, and
  include Fn+Fu. A zero flag returns immediately. The preceding body
  peak includes the unsplit result.
* On continuation, compute b = snd n, charge the explicit projection,
  and include Fb+Fu. All operands of (b,u) lie within the current input
  and the allocations this iteration has made. Fcur plus those allocation
  bounds therefore supplies D0. Charge construction, include the resulting
  F and trim. This reestablishes the accumulator invariant. The fuel spine
  has decreased by one. If b is zero, compression can recreate the state
  on the **next** exhaustion split, which is charged there.

Exact logical values imply identical branch and stop decisions. A spine
of length j permits at most j continuations and one last test. The
predictor's fuel (0,fst x) has length j+1. Its own auxiliary loop cannot
truncate the simulation. Boolean tests of zero in this argument apply to
logical values of arbitrary shape.

## 5. Digits instructions

Read a and b as the two views of x. This is free even when x is a
numeral. Write m and n for their spine lengths. For any v with p ordinary
spine pairs and terminal numeral r (possibly zero), the length is p+r
and the machine weight w(v) is p+digits(r). The last ordinary pair must
have a nonzero head, since otherwise it would compress. Thus the position
of the last nonzero head, defaulting to zero, recovers p. After j steps
of `spineInfo` the counters are j and the last such position through j.
The length of v supplies exactly enough fuel. Doubling from one to the
first power strictly greater than r takes digits(r) steps, including
zero steps for zero. This proves the measurements using logical trees.

The defining terms compute the following results even for arbitrary
heads. Addition prefixes n zeros to a and monus drops n heads from a,
by induction on n applications of successor or right projection.
Multiplication starts at zero and adds m to the length each round,
preserving numeral shape. Reversed monus followed by a nonzero test
computes strict comparison. Testing both differences for zero gives
length equality. Division handles zero divisor separately. After j
successful subtractions the quotient is j and the remainder is a with
jn heads removed. The next comparison stops when fewer than n remain.
For n positive, m rounds suffice, including the case where the last
subtraction exhausts fuel with remainder zero. This establishes agreement
between the logical call in the predictor and the atomic result.

Now take p for a alone. Put W = max(1,w(a)) w(b), V = min(w(a),w(b)),
D(k) = min(p,k). A drop traverses D(k) pairs and allocates J(k), where

    J(k) = 0                           if k ≤ p
           digits(max(m−k,0))          otherwise.

At equality it reuses the terminal cell. Past it the result retains
nothing. This follows by stripping one ordinary pair at a time in
`cdrop`. In the table, time is one plus work plus allocation. A yes
means that old fresh storage up to F(a) may survive.

| Instruction | Work | Allocation | May retain a or a suffix |
|---|---:|---:|---|
| add, n = 0 | 0 | 0 | yes |
| add, n > 0, p = 0 | w(b) | digits(m+n) | no |
| add, n > 0, p > 0 | w(b) | n | yes |
| monus | w(b)+D(n) | J(n) | n ≤ p |
| mul | W | digits(mn) | no |
| lt or eq | V | digits(result) | no |
| divmod, quotient zero, p = 0 | V | digits(m+1) | no |
| divmod, quotient zero, p > 0 | V | 1 | yes |
| divmod, quotient q > 0, k = qn | W+D(k) | digits(q)+J(k)+1 | k ≤ p |

Indeed a zero prefix on an ordinary spine stays ordinary. A zero
quotient gives (0,a), with V zero for zero divisor. A positive quotient
forces an ordinary outer pair. These cases exhaust the constructors in
`primCV`. For the last row q ≤ m and 1+m−k ≤ m, so the input width
suffices, as it does for any suffix. For (0,a) use M(a)+1 and for
ordinary addition M(a)+n. Numerals use their exact lengths. Adding the
retained allowance to allocation covers R and hence all four storage
fields. Zero can use zero and identity addition can return a's description.
The maximum of input and output caps covers an atomic transition.

## 6. Why collective refinement preserves coverage

Fix an arity and split a state into views by taking successive heads
and a final tail. For a set I of pinned indices define G(v,I) as the
union of R of pinned fields and E of all others. On entry with positive
fuel the outer pair is ordinary, hence the state s is exactly its right
child. The sum C computed by `groupCap` bounds |G(s,I)|. Each split used
to compute it covers its view by §3 and numeral weakening, even if the
query charges for a hypothetical new root. With no body run no refinement
is needed.

### One transition

Interpret Whole i and Elements i as R and E of field i of the **current**
state. Interpret New as the universe of possible identities. A set of
origins denotes the union of its interpretations. The assertion for
`Facts` is inclusion of R and E in the respective denotations, agreement
with every known zero test and recursive validity of any stored fields
on views. The seed satisfies this assertion by construction. Every tuple
shell allows New and forgets its zero test, so even zero padding works.

The following cases prove preservation by induction on selected code.

* Forgetting shape can bound both sets by an allowance for R. A head
  lies within E. A tail keeps a subset of E and can gain a numeral root.
  With stored fields the right view needs this same allowance unless the
  left is definitely nonzero. Changing a numeral root preserves every
  child view, zero test and element. This also explains why stored facts
  survive a compressed construction.
* Assembly allows New for the shell. Its elements are covered by R of
  the left and E of the right. Compression only occurs with empty element
  sets here. Zero has empty sets. Composition chains the assertions.
  Joining unions allowances, retaining only common facts, so either
  alternative satisfies the join.
* By §5 addition introduces only zero heads and monus removes heads.
  Both allow New for changed spine cells and retain at most the original
  elements. With zero second argument they return a itself. Multiplication
  and comparisons have no elements with storage. Division assembles a
  numeral and a suffix, or zero and a for zero divisor. The opaque rule
  allows everything.
* A body with syntactically zero flag runs at most once. Its two outcomes
  are the second projection of the input and the second projection of the
  body on that state. A known fuel test selects one. For adjacent such
  loops, applying the next test separately to both alternatives before
  joining still includes the actual path.
* For a general loop start with the second projection and repeatedly
  join with the second projection of the body on the current approximation.
  Each join can only discard field structure or zero information and
  enlarge origin sets. The initial finite field tree and finite origin
  alphabet force termination. At equality the assertion covers zero trips
  and is closed under one body run, including early return. Positive
  remaining fuel preserves the state physically. Exhaustion can repack
  and split a numeral, which explains the final New on whole storage.
  Its views and elements remain valid.

Apply this lemma to the body and project the next state u. Splitting
with operational projections also covers views by forgetting any new
numeral identity. The analysis collects the dependencies of R for pinned
outputs and E for the rest. Pin every Whole dependency and repeat. This
terminates since indices can only be added. At acceptance no required
set contains New and every required Whole index is pinned. Every
Elements dependency is covered even for a pinned input since E ⊆ R.
Consequently G(u,I) ⊆ G(current,I). Induction over executed bodies gives
containment in the **same initial union** throughout. A skipped candidate
still participates in the analysis of an enclosing body.

### Spending the budget once

A stronger induction for `refineD` returns a covering description and
an extra bound on the weight of R outside the initial union. For a
pinned field this extra is zero. For another field it is B, since all
elements lie inside. Thus U can fall to min(U,C), H to min(H,U revised)
and F to min(F,U revised + B). An ordinary tuple adds one to the two
extras. Its F can fall to min(F,C+extra) while its other caps stay valid.
Missing children or a zero left view cause the walk to return the old
description with extra F. This covers even a compressed shell weighing
many units. The induction counts the union once regardless of aliases
and discharges the refinement premise of §4.

## 7. Closing the step

Expanding every occurrence in the annotated input gives exactly
L = 3 + 2(|s|+|i|) logical nodes, including the unary size annotations.
Hence M = L suffices, and the initial fresh sets are empty. The worklist
of B.4 partitions the remaining occurrences into pending subtrees.
Processing a pair contributes one and replaces it with its nonempty
children. Processing a numeral contributes its digits and removes the
whole subtree. The prefix count from §5 decreases by one on each ordinary
right edge. Each visit consumes at least one logical node, so L visits
suffice. The resulting H0 counts canonical storage once per occurrence.
Identifying equal cells can only reduce it. Every later inherited live
set is a subset of the initial heap.

Apply the local simulation with no external frames. All fresh live
cells at any time are among the allocations of the step, giving both
P and A as bounds. Adding H0 to their minimum proves the space claim.
Time and cumulative allocation follow directly. Projection onto a
smaller schema preserves each remaining inequality. All analyses above
are finite, the generated core uses bounded loops, and intrinsic logical
calls embed finite defining terms. This also gives termination.

## 8. Implementation correspondence and evidence

* [Library](../src/Core/Library.hs) selects instructions once per
  compilation. [CostProgram](../src/Core/CostProgram.hs) translates that
  same Code representation. Digits enables primitive prefix matching,
  and Reference expands library definitions. The loop rules above apply
  to KRepeat instructions after selection.
* To see why selection preserves values, induct on the right-spine
  length. Repeating a body that always returns (one, f s) implements
  counted iteration. Identity fixes every state and zero fixes its own
  output. For the guarded rule in §6.0, states with first field zero
  remain unchanged for every remaining count. From any other state
  the next state is f s, and the machine tests its first field before
  continuing. This proves the rule including zero fuel and atom states.
  In the tagged repeat expansion the initial flag is one. Each active
  step computes h on the payload and the last projection keeps only
  the payload. The machine can therefore discard the tag on every
  back edge after testing it. For cond, the two expansions in §§3.6
  and 6.0 both execute exactly the arm selected by the test on the
  original input. Costs refer to the selected machine instructions.
* [Build](../src/Core/Build.hs) implements bindings by environment
  projections. Extending with (a,x) puts the new value on the left and
  the old environment on the right. Loops carry state with the environment.
  Predictor simplifications in [Opt](../src/Core/Opt.hs) need to preserve
  logical values. Association preserves composition, projecting a constructed
  pair selects the corresponding expression, and discarding an unused
  computation is valid by totality. The cost of the selected step is
  already data at this point. The interpreter can therefore prepare
  the generated term directly and obtain the same fields as a saved
  predictor. The simplifier normalizes composition once at entry.
  Subterms inherit that form and the composition constructors restore
  it when rebuilding a chain.
* [Eval](../src/Core/Eval.hs) accelerates recognized predictor helpers.
  The comparisons to check are the last nonzero position and digit count
  in §5 and the fuel-bounded traversal in §7. For `initialWidth`, let n
  be the spine length of the argument. After j successful trips the
  counter is j and the threshold is 2^j. Another trip occurs exactly
  when the threshold is at most n and fuel remains. Since digits(n)
  is at most n, the final counter is digits(n), including at zero.
  The shortcut preserves the original tree in the first field. It
  uses the length only for the counter and threshold.
* The interpreter matches `make`, `firstD`, `splitD`, `sndReport`,
  `pairReport` and `sequenceReport` by complete compiled definition.
  It also matches fixed portions of `repeatStep`. Each matched binding
  extends the environment with a pair. The entry block ends before
  the fuel test's branch. The next block starts after the body call,
  and the rebuild block ends before trimming the result. A shorter
  block can start after the refinement when the refinement itself
  does not match. The exact compiled instruction sequence determines
  whether a block applies. Only those instructions are consumed.
  Branch recognition uses the complete conditional expansion from
  §6.0, so neither a skipped body nor a skipped rebuild can run.
* [PredictorHelper](../src/Core/PredictorHelper.hs) translates these
  definitions to Haskell at build time via [graph lowering](../src/Backend/Arena/Graph.hs).
  A graph reference denotes the same logical value as its defining
  expression. Projections of known pairs return their respective children
  even for compressed numerals. Sharing identical operations preserves
  their results by purity. Each conditional chooses its zero or nonzero
  arm on the original input. Induction over the validated definitions
  therefore reduces the comparison to the same Core value operations
  and the addition and comparison intrinsics. The generator rejects
  residual loops and unsupported operations. These helpers require no
  assumption that the argument is a well-formed description.
  [Report](../src/Core/Report.hs)
  selects the published fields from the wrapper. These implementation
  details, host arithmetic and the interpreter remain trusted.
* Run `sh test/proofs/run-description-checks.sh` from the repository
  root. The harness exposes private definitions in temporary module copies.
  It compares generated descriptions with independently collected identity
  sets for shared and distinct graphs, varying the inheritance cut and
  available child detail. It compares the entire prepared result with
  ordinary Core evaluation before projecting report fields. It also
  executes with an outer frame retaining the input. The run covered
  123,165 cases per model. Run
  `cabal test --offline telomare-test` for the compiler and whole-report checks.

These finite checks can expose a broken implementation premise. They
cannot establish universal correspondence between Haskell and the rules.
