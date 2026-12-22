# Termination and sufficient fuel

For a finite specialized program satisfying the premises of §§11.2–11.3 or §11.6,
every entered recursive machine reaches its stop flag within its generated
fuel. In particular, exhaustion cannot return a partially evaluated stack.
This is stronger than totality of core repeat, which would terminate even
with too little fuel.

The argument assumes valid proof obligations on all reachable paths,
exact boundary annotations, semantics-preserving specialization and
lowering, and arithmetic on unbounded naturals. It is a paper proof
of the rules with an audit of the [descent analysis](../src/Surface/Descent.hs),
[recursion classifier](../src/Surface/Termination.hs) and
[lowering pass](../src/Surface/Lower.hs).
It does not establish the soundness of the general prover or termination
of all compiler analyses.

## 1. Which calls may be assumed to return?

Form strongly connected components of the finite call graph. Include
calls needed to evaluate measures. Reject any component containing an
internal measure edge. Thus measures and calls to other components can
be evaluated using induction in dependency order. Adding measure edges
cannot merge body components without placing a measure edge on a cycle.

[Surface.Transition](../src/Surface/Transition.hs) projects each invocation
onto calls within the component, retaining the two arms of a branch and
their shared continuation. A proof block contributes calls to descent and
[fixed environment](obligations.md#rule-6) checks. Its calls disappear
from the executable path cost. Both checks use the same search for
parameter positions, with different requirements on the incoming edges.

For structural descent, pick a member of the component and try each of
its parameters in turn. At a call from f to g, suppose g's selected
parameter is j. Argument j must have a recorded origin (i, P) with a
nonempty set P of nonempty projection paths. Every path in P starts
at parameter i of f, so f's selected parameter is forced even if the
actual path depends on the input. The actual path may extend its
recorded prefix by zero or more right edges. Follow incoming calls, rejecting
missing evidence or conflicting choices for a member. Process every
incoming call when first assigning a member, including self calls and
repeated calls from the same caller.

Every member can reach the initial member, so this propagation assigns
the entire component. A successful assignment witnesses strict descent on
every edge. Conversely, starting with the initial parameter of any valid
assignment forces exactly that assignment. Thus the number of attempts
is bounded by the initial member's arity. Completeness here is relative
to the recorded origins and the rule of one fixed parameter per member.

In the nonzero arm of a match, the two projections of the tested
variable are its actual children. The specializer reuses these children
for projections through aliases of the same IR variable. A second match
on that variable can take the pair alternative directly because the
outer test excludes zero. Matching the fields proceeds as usual. This
preserves the original paths and adds no edge for the repeated test.
The specializer restores the previous bindings before the zero arm
and starts each recursive instance with an empty table.

### Deriving the call origins

[Descent](../src/Surface/Descent.hs) first analyzes each specialized
instance with all call results unknown. If a group still needs a bound,
it can also use summaries from earlier components and conditional
suffix induction, as described below. A structured block is acyclic.
A forward traversal visits each join after all its predecessors.

The analysis tracks paths independently of whether their edges are strict.
Each parameter starts at its own root. An alias preserves its path
and a projection appends one edge. Both projections of zero return
zero. Thus a nonzero result proves every ancestor on the path was a
pair. In particular, a nonempty path certifies a strict subtree at
a call if the parent is known to be a pair there. This works even
if the projection preceded the test. A zero result alone proves
nothing about the parent. When a nested match discovers zero, a later
alternative can still pass that child. The specializer retains the
scrutinee for the call so the analysis can record the path before
substituting zero. A constant captured by value has no parameter in
the new instance and cannot carry the caller's path into it.

For a value v and outcome b (zero or nonzero), the dataflow invariant
is that every execution producing b satisfies the recorded facts for b.
An impossible outcome has no such executions. An unknown value permits
both outcomes with no facts. A literal or constructed pair excludes
one outcome. For a projection the nonzero facts include all prefixes
of its path, and the zero fact names only the projection itself.

Entering an arm conjoins the incoming facts with the facts for the
selected outcome. Opposite facts for one path make the edge impossible.
For each outcome of a conditional result, conjoin each arm's entry facts
with its result facts for that outcome. Discard impossible alternatives
and retain the facts common to the remaining alternatives. Every execution
comes through one of these alternatives, so each retained fact holds.
Substitution of an exact projection requires agreement across all
feasible alternatives. These rules establish the invariant by
induction on the block. Calls in proof blocks are analyzed under the
enclosing facts. No facts flow back out of a proof.

The direct pass forgets conditional results and keeps both arms.
For groups that need guard propagation, the full analysis can select
the only feasible arm, retaining its statements and result. It can
also branch on an in-scope projection when one outcome establishes
a pair and the other zero. Those implications give equivalence up
to swapping the arms. A single implication can prove descent but
cannot justify that rewrite. The computation of the guard remains
available for proof checks and data uses.

### Using results of earlier components

Take the dependency order of the original graph, including calls in
proofs and measures. The guard analysis uses summaries only from
dependencies outside the component. Publish the component's
summaries together after its dependencies and its own recursion have
bounds. This permits induction in dependency order. In particular, no
member can use a claim about its own result to eliminate a recursive
edge. The ordinary measure and obligation checks still apply.

For each outcome of a body, project the block invariant onto facts
about formal parameter paths. Forget all local choice indices.
An impossible outcome remains impossible. If an implication has more
than 32 facts, keep only facts at parameter roots. This weakening
prevents repeated calls on both children from doubling the paths
exported at each level of a chain of helpers.

If the call returns that outcome, each retained path has the stated
shape on the corresponding actual argument. Project the actual value
along the path and conjoin its facts for that shape. Every execution
of the call witnesses all these facts, even for constructed arguments
or several formals bound to the same value. These implications alone
provide no projection identity.

For arithmetic tests, spine length is zero exactly on the empty tree.
For a natural literal `k`, a true `k < n` proves `n` nonzero. A false
result proves zero only when `k = 0`. For positive `k`, a false
`n < k` proves `n` nonzero, and a true result proves zero only when
`k = 1`. Equality with zero determines both outcomes. Equality with a
positive literal proves nonzero on success and leaves both shapes
possible on failure. A sum is zero exactly when both operands are zero.
For general operands, a false `a < b` requires either a nonzero `a` or
a zero `b`. Keep the common consequences of these alternatives. If
`b = n + 1`, the second is impossible, so `a` must be nonzero.
These transfers likewise give no projection identity.

### Proving that a helper returns a suffix

Write “suffix of x” for x or any value reached by following its right
spine. Zero is a suffix of every finite tree. A right projection
preserves containment and is strict when applied to a nonzero value.
Suffix containment is transitive. If the two ends of a chain are equal
and nonzero, every intermediate value equals them, since every strict
step decreases spine length.

For an independently bounded component, the abstract value analysis
considers the finite set of claims “member f returns a suffix of its parameter i”.
Check each body assuming the current claims for calls within the
component. Assume only containment, allowing both truth outcomes and
equality. Remove unsupported claims and repeat. Each change removes at
least one claim. At stability, simultaneous induction on the finite
call tree proves every retained claim. The inferred call origins from
these trials are discarded, so the hypotheses cannot establish the
bound used for induction.

For each alternative capable of a nonzero result, record the projections
of which it is a suffix. An exact projection qualifies for itself and
for each ancestor reached by stripping trailing right edges. A pair
rebuilt from both exact fields of a known pair has the same value.
The pair test is essential since pairing the projections of zero gives
a nonzero value. Keep only projections common to every such alternative.
Zero alternatives impose no constraint on containment.

For each retained projection, also join the necessary facts for returning
it unchanged and nonzero. Strict alternatives contribute no such executions.
At a call, translate these facts onto the actual arguments as above,
conjoining them along suffix chains. If a base is known nonempty and
the equality facts contradict the current facts, the result must lie
in its right child. Otherwise a suffix of an already strict child
remains inside that child. Either argument gives a strict path prefix
whose remaining edges all go right. Thus the spine test is sound and
the whole subtree mask at that prefix covers every possible result.
Containment alone never licenses substitution of the base for the result.

### Induction through returned fields

[Returns](../src/Surface/Descent/Returns.hs) checks conditional claims
of the following form. If tests on a result hold, the field at path p
is a suffix of parameter i, possibly a strict suffix. The empty path
denotes the entire result. Tests describe zero or nonzero projections
and can distinguish constructor tags. The proposed paths and tests
come from return expressions, including forwarded results. A proposal
from one arm must be checked against **every** return.

Enumerate control paths through the single-assignment body. References
identify a parameter or a particular call result and a projection path.
Keep constructed pairs and literals, splitting on unknown tests. A
nonzero projection establishes its nonzero prefixes. Only exact shape
contradictions can remove a path. The claims themselves never eliminate
paths. At a return, conjoin the proposed tests with the path facts. On
each compatible path prove the claimed suffix relation by projection,
reconstruction of a known pair, or composition with earlier results
whose tests hold. Zero is always a suffix and is strict only for a
nonempty input. A nonempty right path is strict if its base is nonzero.
Composition is strict if any step is strict.

Start with strict claims for the proposed fields and parameters of all
members. Weaken strict to weak or drop an unsupported claim, repeating
until stable. This process terminates because the set is finite and
claims only weaken. At stability, the bodies establish the remaining
claims under those same hypotheses. To use one for descent, the call
that produced the field must precede the call being justified. Check
the latter's argument using only facts **at that site**. Intersect
possible parameter choices across incoming paths. A strict suffix
supplies the right child as a path prefix. The ordinary classifier
must still find a consistent assignment for all recursive edges,
including calls in proofs. Proof-only code supplies no new hypotheses.

Prove termination and the retained claims together by induction on
the selected rank. Within one invocation, proceed in evaluation order.
Before the first recursive call, there is no in-group result to use.
At each subsequent call the earlier ones have already been justified
at strictly smaller ranks. By induction they have returned and their
conditional claims hold. Thus the site's evidence gives a strict
decrease for this call as well. Once all calls on the path have
returned, the checked return implications hold. This argument also
covers mutual recursion. It cannot justify a call using facts first
learned from that call or its continuation.

The search limits affect completeness. The implementation budgets
4,096 block visits per component, 64 calls per path, 128 field
proposals and 512 initial claims. It proposes local paths up to six
edges deep and literal sibling tags through eight. Exhausting a
traversal budget discards the analysis for that component. Omitting
a proposal never asserts a property of the omitted field.

### Following constructed fields

The full analysis keeps a list of possible values with their required
facts. For every execution there must be a compatible entry describing
the actual value. A constructed pair stores the lists for its two
fields. It acquires no origin of its own. Projection selects a field
and conjoins its facts with those of the pair. For a literal numeral
the left projection is zero and the right is the truncated predecessor.
Projecting an opaque value loses its truth implications. A right
projection can still preserve the suffix containment described above.

Each alternative returned by a conditional gets an index local to the
fresh name of that conditional. An execution witnesses one such index.
Every projection of the result inherits that same choice. Conjoining
facts intersects the sets of permitted indices for each name. An empty
intersection rules out the alternative. Joining feasible paths unions
their sets, with a missing restriction allowing every index. Thus a test
of the tag can rule out an incompatible payload even if the payload
was projected earlier. An unknown tag permits either outcome.

At a join or projection with more than 32 alternatives, the analysis
keeps a unanimous projection if one exists. Otherwise it forgets field
structure and keeps only the implications of each truth outcome across
the entire list. Discarding just the excess entries could hide a parent
or a conflicting child.

At a call, filter out alternatives incompatible with the current facts.
For each remaining alternative, combine its required facts with those
at the call. If each alternative has a nonempty path under the same
parameter and its parent is a pair under these facts, collect the
distinct paths into P. Thus every actual execution supplies a strict
subtree, even if different alternatives use different guards.
Removing duplicate paths within a call is sound
because an execution selects one argument value. Two calls through
fields carrying the same child still contribute two visits.

If that test fails, apply the suffix argument above to the entire
value at the call. All alternatives capable of returning a pair must
agree on a base. A zero alternative lies on every right spine, even
when it has no projection path. Require the call facts to establish
a strict child containing every result and take P to contain that
single path. This reserves the entire child for overlap checks and
leaves all preconditions on the projections in force.

### Retrying specialization

[Elab](../src/Surface/Elab.hs) can retry unbounded groups and optimize
immediate matches in groups that needed the full analysis. It selects
members by their specialization keys because fresh instance numbers
can change. Only the selected bodies may
move an immediate match into the branches that produced its scrutinee.
The conditional must still be the final statement. Each arm retains
its original statements followed by the match on that arm's result.
An execution still evaluates the condition once, selects one arm and
uses that arm's fields. Shared bindings keep their original result.

This exposes separate call sites with their own pattern origins. A
constructed parent gains no path to the original input. The compiler
discards a retry that still has unbounded groups. It checks the selected
IR with the ordinary proof and termination rules before erasure, and
lowering classifies the erased groups again.

Inside a component assign each invocation a natural rank. Use the size
of the selected logical subtree for structural recursion, or its spine
length if every possible path in the group consists solely of right
edges. Each path traverses at least one actual pair, so either choice strictly
decreases in its respective case. Otherwise use the stated measure.
The implementation compares right-spine lengths, which coincide with
values on numerals. Even on a nonnumeral, the fuel arithmetic and the
comparison use the same natural length. This does not certify that an
expression produces only numerals.

Descent must hold before relying on the result of that particular call.
For example, with an impossible postcondition, assuming it for f(n)
before checking n < n makes the check vacuous. [Elab](../src/Surface/Elab.hs)
now emits the decrease first. Results of earlier justified calls can be
used by well-founded induction. This proves termination for every member
together, since each body otherwise contains only finitely many operations.
The end-of-path sum check can use facts learned after justified calls.
[Prove](../src/Surface/Prove.hs) only grants the linear optimization on a
successful uniform check. A failed check followed by verification at
individual callers cannot supply the uniform sum certificate.

### Bounded nested recursion

The [self-hosted verifier](../self-host/Nested.surface) can bound a
path through a recursive group in two stages. Choose one outer rank
per member, nonincreasing on every call. Compare spine lengths with
spine lengths and logical node counts with logical node counts.
On a path starting with outer rank at most N, at most N edges can be
strict decreases. Delete the edges proved strict from the graph.
The original path splits into at most N+1 segments in this graph.

Compute a set of parameters starting with every formal in the group.
Keep a parameter only if, on every incoming edge, its actual spine
length is bounded by some retained caller parameter's spine length.
The descending iteration stabilizes after at most one removal per
parameter. For each cyclic component of the remaining graph, choose
one retained parameter per member that strictly shortens on every
internal call.

Start with those choices and close backwards under one witness per
incoming edge, **including the deleted edges**. Each addition is from
the retained set. At entry let M be the maximum spine length of the
resulting parameters of that member, or zero for an empty set. By
induction on the path every selected or supporting spine stays at
most M, even across an outer decrease.

A segment visits each strongly connected component at most once.
An acyclic component contributes at most one invocation and a cyclic
one at most M+1 by inner descent. With P components, C of them cyclic,
there are at most D = (N+1)(P+C·M) invocations on a path. This bounds
all finite prefixes and rules out an infinite path. The ordinary chain
and geometric bounds below apply with m = D−1.

## 2. Count invocations, including zero arguments

Write B for the maximum direct in-group calls in one invocation, across
all members and paths. Sequential pieces add and alternatives take their
maximum. A shared continuation after a branch is counted once on a path.
These are the recurrences in `countCalls`. Ignore calls to other groups,
which have their own fuel. Let m be the initial rank or an upper bound.

* With at most one child, a chain contains at most m+1 calls.
* For disjoint structural calls, identify each invocation by its path
  in the expanded argument tree. Direct child paths are nonempty and
  prefix-free, with no repetition. Therefore all invocation paths are
  distinct by induction at their first divergence. A tree of m pair
  nodes has m+1 zero leaves, giving at most 2m+1 positions. Sharing does
  not change positions. For each path in P, mark its entire subtree,
  including zero positions, with weight one. A call's mask is the
  pointwise maximum of these masks. It covers the actual path, and the
  call contributes at most one even where possible subtrees overlap.
  The compiler adds weights in sequence and takes pointwise maxima over
  branches. This may overcount correlated choices at distinct calls,
  which is safe for an upper bound. The [Bend path_weight
  law](bend/LAWS.bend) checks this merge in the uncompressed model.
  At each position the resulting weight bounds the number of actual
  child subtrees containing it. A maximum of one rules out duplication
  and ancestor overlap, while allowing comparable paths in different
  branches. See [weighted input paths](weighted-paths.md). Disjoint right-only paths allow at
  most one child since any two are comparable by prefix.
* For B ≥ 2 and a child-rank sum at most the parent rank, count only
  **positive** invocations first. A positive rank r supports at most
  2r−1 positive invocations including itself. With no positive children
  this is immediate. With one, its rank is at most r−1. With k ≥ 2,
  induction bounds the count by 1 + 2 sum(rᵢ) − k ≤ 2r−1.
  A zero invocation has no children. Every edge therefore starts at a
  positive invocation. Counting edges plus the root gives at most
  1 + B max(0,2m−1) ≤ 1 + 2Bm. This covers arbitrarily many zero
  siblings up to the branching limit, even when the sum is tight.
* The sequential consumption rule below gives Bm+1 calls when m is
  the entry spine length and the child inputs follow returned remainders.
* Otherwise, for B ≥ 2, depth is at most m edges. Summing B^j from
  j = 0 through m gives (B^(m+1)−1)/(B−1) ≤ B^(m+1).
  This includes overlapping structural calls. The exponential expression
  would fail for B = 1, which is handled by the chain rule.

### Sequential consumption

After erasure, check a selected input position per member. The
consumption proof uses a fresh set of conditional field claims.
For an invocation on n tokens, let I count invocations with children
in its entire call tree. Prove I ≤ n and, for **each** available
remainder of length r, prove I ≤ n − r. A leaf satisfies both by
suffix containment. A path exposing no remainder still owes I ≤ n.

For an internal invocation, write n₁,…,nₖ for the child input lengths.
The first must be a strict suffix, so n₁ ≤ n − 1. Each subsequent
input must be a suffix of an available remainder of the immediately
preceding child. This includes further advances by a separately
verified helper. Thus nⱼ₊₁ ≤ rⱼ. An exposed parent remainder must
be a suffix of an available final child remainder, giving r ≤ rₖ.
Use r = 0 when there is no exposed remainder and take rₖ = 0 if the
last child supplies none. A known zero field also needs no final
child remainder. By induction on the children,

    I = 1 + Σ Iⱼ ≤ 1 + Σ (nⱼ − rⱼ) ≤ 1 + n₁ − r ≤ n − r.

Each internal invocation has at most B children. Counting edges plus
the root gives at most Bm+1 invocations, including failures on empty
input. This is the bound used by `KConsume`. A second call on the
original tail or a return of the first child's remainder after a
second child can violate these premises. If the proof fails, the
previously justified fuel plan remains in effect.

## 3. Threading a safe size

The call bound requires only an upper bound at entry. The self-hosted
native backend can use the exact count there. Its arena contains an
acyclic graph of immutable values. A numeral contributes its magnitude,
and each pair contributes one plus the counts of both children. Induction
over the graph gives the expanded count even when both edges read the
same cached count. Collection invalidates the cache before reusing a
cell. If counting fails, the step refuses the input before entering the
loop. The following argument covers explicit size companions in Core.

For each demanded value v the spine length of its companion bounds its
expanded node count.
The boundary supplies exact counts, and a size numeral counts itself.
A literal n has n nodes. With child companions A and B of lengths a and b,
pairing uses ((A,B),a+b), of length 1+a+b. A projection recovers the
selected companion from the head when present. Otherwise it takes the
tail of the numeral, of length max(0,a−1) for a parent bound a, since
a nonzero parent contributes one node. Even when both child companions
are zero, their pair is the nonzero numeral one. Disjoint siblings
can now have very different bounds, so a reconstruction must count both.

Addition prefixes exactly the spine length of the second operand in zeros
to the first argument. Adding zero on the left converts a companion to
its length before arithmetic on bounds. Arithmetic results carry no
saved children, since their shape can differ from either operand.
Monus returns a suffix. Multiplication returns a numeral whose own value
is its count. Comparisons need at most one. Division returning (q,r)
needs at most 1+q+a because r is a suffix even for zero divisor.

Demand starts at external calls requiring node bounds and propagates to
operands, both branch results, all actuals of demanded parameters, and
callee results. Each variable or result is added at most once. The
transformation passes the extra arguments and returns demanded results
with their companions, selecting the same branch for both. Induction on
the terminating source evaluation now gives the bound at every entry.
This order avoids assuming the generated machine already has enough fuel.

## 4. From invocations to machine iterations

Let N bound the number of invocations and J bound the number of join
frames pushed locally per invocation. The recurrence in `countJoins`
counts a push plus the selected branch and its continuation. It follows
the continuation of a nontail call without counting the callee's pushes.

### Two-phase recursion

Suppose the group has one member, exactly one continuation, B = 1 and
J = 0. Every saved frame comes from the same non-tail call site. Its
continuation cannot call the group again, since that would count a second
call on a path. Thus all recursive entries precede all pending returns.

At each descent entry the state holds the current arguments and the
pending environments, newest first. Tail calls preserve the stack.
Non-tail calls prepend the free variables saved by the unique continuation.
The base case stops with the stack and its answer. Each entry takes one
repeat step, so N fuel positions suffice, including the final stop.

There are at most N−1 frames. Each push adds one right-spine node, even
when the saved tuple is empty and the resulting pair is compressed as a
numeral. Use this very stack as iter fuel and retain it in the state.
At each iteration the fuel and remaining stack agree. The body uses the
top environment and current answer to compute the next answer and advances
the stack to its tail. This preserves the invariant until both are empty.
The [Bend ascent law](bend/LAWS.bend) proves this fold for arbitrary stacks,
answers and continuation terms. The correspondence of saved environments
and compiled continuations to source bindings remains a lowering premise.

### General machine

Each iteration enters a member, pops a saved continuation, or finishes
with an empty stack. A saved frame contains the continuation tag and
the free variables needed after binding the returned value. Calls enter
the selected member with its arguments. A tail call preserves the stack.
A push records a single pending resumption, and the return dispatcher
removes exactly that frame before continuing. Thus each frame accounts
for one future pop. A join push occurs within a transition.

The return dispatcher uses each tag as a zero-based index. In
[`toTail`](../src/Surface/Lower.hs), a non-tail call reserves its tag
before translating its continuation. A conditional translates both
branches before reserving the join tag and translating the code after
the join. The traversal in `konts` follows that same order across all
members, so each index selects the continuation that saved the frame.
The [tree size regression](../test/cases/ok_tree_join.surface) exercises
both kinds of frame together.

With no stack, at most N entries suffice and the last one stops directly.
Otherwise at most N−1 call edges save frames, at most JN join frames are
pushed, and one final empty-stack dispatch stops. The bound is

    N + (N−1) + JN + 1 = (2+J)N.

This is precisely the multiplier used by `fuelE`. Prefixing one node
computes length plus one even on a nonnumeric spine. Scaling uses
multiplication of lengths, and `powT` starts at one and multiplies by B
once per exponent node. Each repeat iteration consumes one available
fuel position, including the last stop. The transition bound therefore
proves the claim.

## 5. Executable checks and limits

Run `cabal test --offline`. The surface cases cover mutual recursion,
disjoint trees, overlapping calls, measured chains, splitting and
exponential branching. `ok_fuel_join.surface` combines a branch continuation
with a zero-rank sibling. `bad_circular_measure.surface` checks the order of
descent and postcondition use. `bad_fuel_cycle.surface` checks indirect
dependence of a measure on its own group.

`ok_mutual_positions.surface` exercises a six-member group whose valid
assignment fell beyond the previous 4,096 combination limit.
`bad_mutual_positions.surface` checks conflicting origins across calls.
`ok_fuel_positions.surface` checks that disjoint descent takes priority
over an overlapping alternative.
`ok_match_retry.surface` checks two callbacks to one recursive definition.
The independently bounded instance retains its body. `ok_match_mutual.surface`
needs specialization in both members. `bad_match_parent.surface` and
`bad_match_obligation.surface` exercise rejection after a retry.

[ParserDescent](../test/ParserDescent.hs) compares the interpreter and
the lowered prefix parser against an independent reference, checks
the emitted linear fuel expression, and exercises failed parses,
mutual recursion, reused input and stale remainders.
Tests compare observable results and do not trace every stop flag.
Exponential fuel can still be impractical to construct.
