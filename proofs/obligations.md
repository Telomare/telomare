# Soundness of surface obligations

For a finite specialized program, suppose each assumption is justified
at its point of use and recursive dependencies meet the
[termination conditions](termination-and-fuel.md). A derivation by §12
then establishes that the goal evaluates to a nonzero tree for every
input satisfying the premises. In particular an unreachable branch
requires premises with no concrete model. This is a partial correctness
argument for the rules. It also describes the implementation checks
needed to apply them. It is not a verification of the Haskell prover.

## Reading the symbolic state

Interpret a world by assigning finite trees to its unknowns. Each
arithmetic variable is a natural. For a tree unknown the variable denotes
its right-spine length. A binding is an equality of trees. A constraint
is a linear expression at least zero. A folded call equates its result
to the value of that specialized function on the recorded arguments.
A product entry fixes a variable to the product of its operands. These
last two equalities can be true semantically even when the arithmetic
solver has no way to exploit them.

Each world also records pure primitive applications whose results use
fresh unknowns. The recorded result denotes the operation on the full
ordered operands. Equal spine lengths alone do not justify reusing a
tree result. Resolve both operands under current bindings before reuse.
When a later match permits exact computation, unify the earlier result
with that value. Determinism justifies the equality. Forks inherit only
the parent records, and an isolated lemma starts with an empty cache.
No call-site checks are cached by this mechanism.

The invariant is coverage. Every concrete execution reaching this point
has an extension to at least one current world that agrees with the
computed variables. Conversely a world may admit more assignments than
can occur. This direction matters when discarding information.

### Boundary sizes

At the entry to `step`, §8.4 identifies each supplied size with the
logical node count of the corresponding tree. When the proof uses that
number, record it against the tree's unknown in the current world.
Omitting the relationship for an unused size only weakens the premises.
An arbitrary input to a signature proof receives no such association.

Write N for node count and L for right-spine length. A numeral has
N = L. A pair has N = 1 + N(left) + N(right) and L = 1 + L(right).
Hence N ≥ L for every tree, and L = 0 implies N = 0. Give each measured
unknown a distinct count variable and the inequality N ≥ L. When a
binding reveals a numeral, pair or alias, equate the old count with
that of the revealed value before waking calls. A shared subtree uses
the same count variable at each occurrence. The pair equation adds
both occurrences even if they are identical.

To refute a proposed branch, include its inequalities with the connected
path constraints. For each measured variable in the query, try adding
L ≥ 1. If this is infeasible, every concrete execution on that branch
has N = 0 for that tree. Conjoin the inferred zero counts and check
again. For example, a zero sum of two spine lengths forces both counts
to zero, contradicting a positive sum of counts. These consequences
apply only under the proposed inequalities. The opposite branch must
derive its own. This is a sufficient test and can miss implications.

## Rules 1–3

1. Computing a known expression substitutes an equal value. Pairing a
   zero with a numeral is numeral successor. Projecting zero gives zero.
   Projecting a positive numeral gives zero and its predecessor. Unknown
   calls can be represented by fresh results as above. Equal calls can
   share a result by purity, though the caller must still justify any
   preconditions. Unfolding replaces an equality by the defining body.
   When a deferred result is unified with a newly computed value, the
   real evaluation satisfies that equality. For a pair equal to numeral
   n this requires n positive, a zero head and tail n−1. A proof that
   Nat holds permits identifying the tree with its length as a numeral.
2. An unknown tree is either zero or a pair of fresh components. In the
   pair case the length is one plus the tail length. An integer test
   L ≥ 0 splits into L ≥ 0 and −1−L ≥ 0. These alternatives cover every
   valuation. An obligation must hold in every possible branch. A fact
   from just one of several surviving branches cannot be exported.
3. A branch test justifies its own outcome. A formal precondition is
   available because it is an obligation at each entry. An assertion
   becomes available only after proof. A constant nonzero result still
   requires checking obligations inside its computation. In particular
   erasing an annotation is justified only after checking its predicate.

Induction over the statements of a block now preserves coverage provided
the remaining rules justify calls and arithmetic. A failed proof can be
assumed for diagnostic recovery only if the failure prevents acceptance
of that verification. A retry under caller facts must independently
establish the obligations under those facts.

Verification reuses the first pass when no instances need caller facts.
The second pass would have the same verification context. Retain every
failure as well as the finished lemmas. Both main and standalone
instance verification discard their final results. Inline evaluation,
induction and state invariant checking still need the original results.
The full program still supplies termination dependencies and runtime code.

### Direct proof of a slice

When the set of caller-dependent instances is empty, first try the
reduced block without inferred shape or spine claims and without
searching for new induction lemmas. A folded result still represents
every possible return consistent with the explicit assumptions. Equal
calls can share it and evaluation can resume when their inputs change.
Omitting proved facts enlarges the set of possibilities. Every remaining
obligation, including nested checks and decreases, must hold throughout
that set. Each callee still needs its own verification.

Accept this attempt only if it finishes within its statement budget,
records no failure and establishes any required sum of child measures.
Ending a branch on a missed obligation records a failure even inside a
predicate. If any condition fails, start the ordinary proof of the same
slice from the incoming state. Discard trial worlds, diagnostics and
budget consumption. When a callee needs caller facts, go straight to
the ordinary proof so every required call site is checked.

### Demand and interval reasoning in step

For the first attempt, work backwards from the checks in the main block.
The induction invariant for a block is that inputs agreeing on the
requested observations encounter the same checks and give equal requested
observations of the result. A binding may require no observation, just
the right-spine length, or the whole tree. The maximum of all uses,
including those in alternative arms, covers each use.

* The synthetic entry for a signature introduces arbitrary inputs with
  `SUniversal`. Each introduces a fresh tree with no assumptions or
  checks. Retain the binding if any remaining statement or the requested
  result observes the tree. Otherwise all assignments to it give the same
  observations. Removing that binding preserves the set of cases for
  every other input.
* A pair's length is one plus its tail length. Replacing its head by
  zero preserves this observation. Taking a first projection requires
  the whole input. A second projection needs only length when the result
  needs only length, including projection from zero.
* All current arithmetic operations use only the length of the right
  operand. Multiplication and comparisons also need only the left
  length. Addition, monus and division can retain parts of the left
  tree, so a whole result requires the whole left input.
* Length determines a conditional's zero test. Discard a conditional
  only when both transformed arms contain no remaining statements and
  its result is unused. Keep all calls with whole arguments, assumptions,
  decrease checks, failure statements and obligations, including those
  that occur while computing an otherwise discarded head. This preserves
  call and predicate inputs needed by induction. The main output has no
  verification demand.

On this transformed block, a second argument establishes **coverage**.
A conditional with two statement-free numeral literals may return a
fresh unknown numeral between the endpoints. Each concrete run supplies
an assignment to that variable. A comparison immediately feeding such
a choice may similarly use a fresh flag between zero and one. Retaining
that flag for later uses covers the actual result. Forgetting the
correlation between guard and literal adds possibilities. Proving the
goal for all of them suffices. This applies only during main verification.
Function verification and predicate replay retain their existing rules.

If the ordinary proof of the slice fails or runs out of statements,
discard its entire state and repeat with the original proof prefix and
exact branching. All attempts start with the same completed instance proofs,
empty world and fresh budgets. No trial lemma can justify the retry.
The prefix drops only a final sequence of pure bindings without calls
or checks, inspecting both arms of each conditional.

### Demand in recursive instances

For standalone verification the result has no demand. A postcondition
that examines it supplies its own demand through an explicit obligation.
Apply the same backwards rules with exact branching and two additional
ways to discharge work.

* A block returning a positive literal satisfies a nonzero goal. A
  conditional that returns such a result in both arms also satisfies
  it, by induction on its decision tree. Require every preceding
  binding and each arm to be free of calls and proof statements. This
  permits skipping some exhaustive match checks and assumptions without
  losing any nested obligations or measure checks.
* An unused call result can be discarded when the current pass has
  no verification duty at that call. The first pass verifies each
  specialized body separately. If any uncontracted body fails, the
  second pass retains every call to such a body with its whole arguments
  and the control flow reaching it. Otherwise the independent proof
  suffices. The caller's explicit preconditions and decreases are
  separate statements that remain subject to verification. This argument
  depends on checking the original graph for termination, including
  calls with discarded results.

Thus the remaining checks occur on the same concrete paths under the
same observations. In particular, keeping each decrease statement,
both measures and the conditions controlling it preserves the sum of
child measures along each path. Dropping a computation can still remove
a useful symbolic case split. If the ordinary proof of the slice fails,
exhausts its budget or misses the linear sum bound, retry the original body from
the same incoming lemma cache with a fresh world and budgets. Select
one complete result. If only the reduced attempt succeeds, it supplies
its own linearity evidence. A failed retry supplies none.

Before either standalone or entry verification, scan both arms of every
conditional for a remaining goal. These include calls to instances
currently requiring caller facts, failure and decrease statements, and
obligations outside the positive-literal rule above. An assumption only
supplies facts to other checks. Recursively scan its computation for
goals even when its value is unused. If there are no goals, no symbolic
execution is needed. In particular there are no child measures to sum.
Rescan on each verification pass as new caller duties emerge. The entry
uses the final set of duties. Independent instance failures still reject
the program and the full graph still goes through termination checking.

## Rule 4 and recursive dependencies

For each component of the call graph, assume the contracts of already
verified dependencies. Prove the contracts of all members simultaneously
by induction on entry rank. At a recursive edge first establish the
callee's precondition and strict descent. Structural descent may be
certified by pattern origins. Only then is the induction hypothesis
available for the result. Verify the postcondition on every return.
This proves the induction step, including the base case where no smaller
rank is possible.

The graph here includes calls in proof blocks and calls whose values
are discarded. In particular, the condition of `if f n then 1 else 1`
may contribute an assumption even though the compiled value is always
one. Checking only the optimized graph would allow f to justify its own
false guarantee on unchanged arguments. The compiler now uses the
unerased graph for verification and checks the execution graph separately
during lowering. Removing edges can split a component but cannot create
a new cycle. A sum bound for all child ranks remains valid for a subset
because ranks are nonnegative.

### Resuming folded calls

A folded call records its last resolved arguments. A binding may
refine them, for example by exposing a pair inside a list. In that
case check again whether evaluation can proceed. Record the new
arguments even if the current unfolding limit prevents evaluation.
Returning from a recursive call can remove that limit without
revealing anything about the suspended computation.

Keeping the result abstract preserves every possible return value
consistent with the existing facts. Resuming evaluates the same call
under the current branch's refinements and equates its return value
with the recorded result. This can rule out inconsistent branches.
Neither choice discharges a safety obligation at a call site. Those
checks still run when verifying the call, even on a shared result.

### Zero results of folded calls

[Surface.Shape](../src/Surface/Shape.hs) asks which arguments individually
guarantee a nonzero result on successful return. If position `i` has this
property, a zero result implies argument `i` is zero. If that argument
is itself a folded result, apply the same rule to its inputs before
unifying it with zero. Each step uses a checked implication for that
particular call. This order preserves the evidence before unification
wakes calls and replaces their symbolic results. The same rule applies
when replaying a known zero result in a fresh induction proof.

Translate each erased body to a sufficient condition for a nonzero
value. A pair or positive numeral is certain. A projection, primitive
or zero literal supplies no guarantee. Bindings preserve the condition
for a value. A conditional has the sufficient condition
`yes AND (test OR no)`. If the test is known nonzero, the first arm
suffices. Otherwise both arms must establish the result. A call
substitutes the actual argument conditions into its callee's summary.

A summary is either unconditional or a set of sufficient positions.
The unconditional claim also covers calls with every argument zero.
Conjunction intersects the sets and disjunction takes their union.
Within each recursive group, start with unconditional claims and
intersect each proposal with the result of analyzing its body under the
previous proposals. Every changing round removes an unconditional claim
or at least one position. The full call graph orders the groups because
erasure can only remove edges.

Before using any proposal, replay every claim in the group with
Booleans. Mark just the proposed input nonzero, or none for an
unconditional claim. A failed replay discards the group's claims.
Successful replay justifies them simultaneously by induction on the
height of a finite evaluation tree. Each completed subcall in the group
has a smaller tree, and calls outside the group use previously checked
claims. The translation rules then establish a nonzero result under
each proposed hypothesis. This proof concerns successful returns only.
The original call-site checks, obligations, and termination requirements
remain in force.

For example, suppose a loop returns its accumulator on empty input and
otherwise recurs with a pair as accumulator. The recursive call returns
nonzero by the accumulator hypothesis. The base arm returns nonzero if
the accumulator is nonzero. Thus either a nonempty input or a nonempty
accumulator suffices. If the base arm discards the accumulator and returns
zero, the accumulator hypothesis fails and later rounds can remove the
input claim as well.

### Affine spine lengths

Let L be right-spine length. For a folded call on arguments x, look
for an equation of the form `L(result) = c + Σ k_j L(x_j)`. A traversal
that moves two cells to its accumulator for each input cell has
coefficients 1 for the accumulator and 2 for the input. A capture used
only to build elements has coefficient zero. The same equation covers
addition, constant results and preservation of a single argument.

The [prover](../src/Surface/Prove.hs) proposes a candidate on demand.
Run the erased body with all arguments zero, then with a single
argument set to the numeral one in turn. The first length suggests c.
Subtract it from each later length to obtain the corresponding k.
Each probe gets a fresh world and up to eight unfoldings. The probes
share a budget of 512 statements. If they fail to give single constant
lengths within budget, try the sum of all lengths and constant zero.

The probes may miss behaviour on longer lists, nonzero elements or
arguments outside the sample. They supply no facts to the proof.
Check each candidate in a fresh world with arbitrary tree parameters.
Require all free names in the erased body to be parameters. Disable
unfolding and Boolean summaries. Calls in the group receive the
current [induction hypotheses](#mutually-recursive-results). Other
calls may use checked claims from earlier groups in callee-first
order. The symbolic evaluator must establish both
inequalities on every feasible return. An empty set of outcomes or
exhaustion of the separate 512-statement check discards the candidate.

Induction on the height of a successful evaluation justifies the
hypothesis at each recursive call. Substitute the actual lengths for all
parameter positions simultaneously. The result remains an unknown tree
with one extra linear equality. In particular, nothing follows about
the contents of its head. Ordinary call-site and termination checks
still apply.

### An unconditionally empty result

An equation with zero constant and all coefficients zero says the
result always has length zero. The same induction checks this case.

For example, after specialization `filter (\_ -> False)` returns
zero on an empty list and the recursive result on a cons. Induction
on successful evaluation height gives zero in both cases. The
hypothesis applies only to the recursive result. Returning the tail
directly would fail the check because it may still have cells.
The ordinary verifier still checks the predicate's obligations.

### Bounding an argument from the result

When a single function has no exact equation, check each argument
independently. Let a be its spine length and r the result length.
Try these inequalities in order, keeping the first one proved.

| Claim | Consequence for a caller |
| --- | --- |
| `r <= a` | A result with at least n cells requires at least n input cells. |
| `a + r >= 1` | A zero result requires a nonempty argument. |

Check the erased body on arbitrary parameters using the same budget
and induction as for an exact equation. Only direct self-calls may
use the candidate inequality, at the same argument position. Other
callees may use checked claims from earlier groups. Require at least
one feasible return and prove the inequality on every return.

For example, `takeWhile` returns zero or one cell followed by the
recursive result on the tail. The first inequality follows by adding
one to both sides of the hypothesis. A function emitting two cells
per input cell fails this check. The first inequality also holds for
`any`, whose true result has length one. For `all`, the second
inequality holds because the empty input returns true.

Assert the proved inequality when creating a folded result. A later
test of that result can then establish an independent lower bound on
the argument. The [callback induction](#rule-6) can keep that bound
even if the predicate depends on another argument that changes.

### Preserving an empty argument

If neither inequality is proved for position k in a single function,
try a weaker form of the first. If argument k is zero, the result is zero.
This needs independent evidence. A
nonzero argument implying a nonzero result does not establish it.

Use the same bounded check on the erased body, fixing only parameter
k to zero. On a direct self-call the hypothesis supplies a zero
result length only after proving that the new argument at k is zero.
For other callees use only checked claims from earlier groups.
For example, in `concatMap (\_ -> [])`, the recursive result is empty
by induction and the sum equation for `append` gives zero for
`append [] result`.

Require at least one feasible return and prove length zero on every
return within the separate budget. The same induction on successful
evaluation height applies. At a call with argument k known to be
empty, the result length is at most zero and hence zero. The source
obligations of the callback still have to hold.

### Mutually recursive results

For a group with several members, propose an equation for each member
in terms of its own parameters. On a call to g, substitute the actual
arguments in g's order, even when the caller passes a permutation of its
parameters. Check every proposed conclusion on its own body under the
same collection of hypotheses. An unsupported claim moves to its next
candidate or disappears. After **any** change check all remaining claims
again. A branch previously excluded by a peer's claim may now be feasible.
For instance, if f copies a cell and calls g, its length proof can pass
under an invalid hypothesis that g copies every cell too.

Keep the jointly established equations. For each remaining member
try two lists of alternatives per argument. With a the argument length
and r the result length, try `r <= a + d` and `r >= a - d` separately
for d from zero through the number of other group members. For example,
if f consumes one cell without emitting any, then g consumes one and
emits two, `r <= a` for f and `r <= a + 1` for g are preserved together.
The offset limit bounds search and may miss valid claims. The final
alternatives are the empty-argument implication for the upper bound
and `a + r >= 1` for the lower bound. Check conditional claims with
their specified argument zero and apply them only when that premise
holds on the actual arguments.

In each phase every failed round removes at least one alternative from
finite lists. A successful round proves the conjunction by induction on
successful evaluation height. At a leaf, no call in the group contributes
a hypothesis. For a larger tree each such call has a strictly smaller
evaluation tree, so all the claims used for that call are available
by induction. This argument applies to the final round alone. A
discarded hypothesis cannot justify a published claim. Proof of safety
and termination remains separate.

### Propagating caller facts

Start with the uncontracted instances that failed independent proof.
Each call to one of these instances now carries a duty to prove its
body safe under the facts at that call. A shared folded result alone
cannot discharge that duty. The prover may have obtained it while
evaluating a predicate with checks disabled.

Process components of the full graph in dependency order. In a component
verify all remaining members with the current set of call-site duties.
If an uncontracted member fails, add it to the set, discard the attempt's
diagnostics and lemmas, and repeat for the remaining members. Each retry
removes at least one member. Earlier components cannot call into this
one, so their completed checks remain valid. A declared contract always
requires independent verification. Keep every failure in the final
attempt and check the entry block with the final set of duties.

Only the initial independent pass can establish a linear bound. Remove
all instances requiring caller facts from that evidence. In particular,
the measure of a helper checked inside another invocation cannot pay for
the enclosing invocation's children. In the [regression test](../test/Main.hs),
`f 5` calls `helper 100` and two copies of `f 4`. The child measures sum
to 8, exceeding the parent's 5. Letting the helper replace the parent
measure with 100 would grant an unsound linear fuel bound.

## Rule 5

Lengths are naturals on every tree. On numerals they give the whole
value. The [intrinsic argument](resource-prediction.md#5-digits-instructions)
gives the operations on general trees as well. Addition prefixes zeros.
Monus drops heads. Thus preserving only the exact result length is a safe
weakening for unknown shape. For nonnumeric left operands the prover
expands constant prefixes up to 4096 and uses length constraints beyond
that. A larger positive addition also retains its first zero head.
Narrowing the count to an Int could turn a positive prefix into zero.

A product with a constant is linear. A fresh variable for the other
products can be assigned the actual product, including when reused in
opposite order. For a product variable in a query, try to refute
`a ≤ 0` and `b ≤ 0` separately using the current world's constraints.
If both refutations succeed, every concrete assignment has `a*b ≥ 1`,
so the solver can use this extra linear inequality. Factor expressions
can refer to earlier products. Their variables predate the fresh result,
so induction in creation order justifies these bounds. The prover
recomputes them for each query because guards can strengthen the facts
after multiplication and different branches can have different bounds.

For positive divisor b, quotient q and remainder length r
satisfy q ≤ a, r ≤ a and r < b, where a is the dividend length.
For constant b also impose a = bq+r. Zero divisor returns (0,dividend).
Comparison and numeric equality decide lengths, while structural equality
can use reflexivity on identical trees.

To prove L ≥ 0, refute its integer complement. The
[linear arithmetic proof](linear-arithmetic.md) shows how exact equation
elimination and finite boundary cases preserve integer feasibility. This
decides the linear constraints of each world. Unfolding limits can still
leave calls abstract and exhausted verification budgets must fail the check.

## Rule 6

Let A be the conjunction of selected facts on the arguments and P the
requested property of the arguments and result. An independent lemma
is universal over fresh arguments satisfying A. A caller can use it
only if its arguments satisfy A. Repeated argument positions and all
parameters of P must refer to those same arguments or the actual result.
No unrelated caller facts may enter the fresh proof.

Use independent lower and upper bounds on each argument's right spine.
An upper bound of zero identifies the empty tree, even for an opaque
result. Every pair has at least one cell. Install zero at that position
in the fresh proof only when the bound is proved. Failure to prove
nonemptiness is insufficient.

A lower bound of one exposes a pair. In the fresh proof, give an
arbitrary nonzero tree two fresh fields. For an argument also known
to be a numeral, constrain its fresh length to be at least one.

When the caller proves a stronger lower bound on the right spine, keep
it as a separate fact. For a constant length use the constant directly.
Otherwise check feasibility with the implications available to this
query before doubling the candidate bound from one until it fails.
An inconsistent path would entail every bound.

To see why doubling stops, choose a satisfying assignment after adding
the inferred zero counts. For each measured spine in the query that
was not forced empty, also choose an assignment to the original rows
in which that spine is positive. These witnesses can differ. Once the
candidate exceeds the argument's length in all these finitely many
assignments, adding the condition that the length is below the candidate
preserves every witness. No new zero count is inferred, and the first
assignment still satisfies the augmented rows. The candidate fails.

Bisect the interval to find the strongest lower bound this test proves.
Decreasing the candidate only restricts the rows further, so every
inferred zero remains valid. Given the resulting bound n (zero if
nonemptiness is unknown), check once whether the length is also at
most n. Keep that upper bound only if proved.
Together the two bounds give an exact length without specifying
any element.

Equal actual arguments may give rise to separate facts at different
positions. Check each bound at each position on every recursive call.
Replacing a two-cell accumulator with a singleton preserves nonemptiness
and the upper bound of two. Prepending a cell instead breaks only the
upper bound. An unchanged capture can retain its exact length in either
case.

For a caller-dependent check, the attempt to verify the body on
arbitrary inputs also suggests linear invariants. At each return take
the inequalities recorded on that path. Keep an expression only if all
its variables name the original formals' spine lengths. Replace those
names by argument positions. This excludes local results and fresh
fields of a match. For each expression L, try both L ≥ 0 and −L ≥ 0
independently. For example, a test of x ≤ y suggests both directions
of the equality that could make a swap safe.

These are guesses. The path may even have assumed a failed assertion
for diagnostic recovery. Substitute the actual argument lengths
simultaneously in each expression and require entailment in the caller
before adding it to A. At the header, interpret the selected expressions
on the fresh parameters and fixed captures. On each edge back to the
header, repeat the substitution with the new actuals and prove each
inequality. If a direction fails, discard all conclusions of that
attempt and repeat with the remaining hypotheses. Thus evidence for
`x < y` can survive an update to `(x+1,y+1)` even when both initial
upper bounds fail. Equal lengths alone never identify two trees.

For a folded call, retain a result shape only when each input resolves
to a candidate argument and the caller proves the result zero or nonzero
by the same tests. Record the instance and the ordered argument positions.
In the fresh proof replay that instance at those positions and constrain
its result to the recorded shape. This does not assume anything about
the inputs beyond what follows from the call. For example, a zero
result for a filter is consistent with a nonempty input. At each recursive
edge replay the call on the new arguments without the candidate induction
hypothesis and require the recorded shape again. An unknown result
cannot establish either shape.

A caller-dependent safety proof for a recursive group can instead fix
part of the environment. [Surface.Transition](../src/Surface/Transition.hs)
selects one parameter per member for each fixed value. On every edge the
selected actual must be the selected formal of the source, passed verbatim.
The [incoming edge search](termination-and-fuel.md) includes branches,
repeated calls and calls in proof code. Induction on any sequence of edges
then shows that the selected values are exactly those at entry. Equal
arguments at entry alone give no such guarantee.

Take a snapshot of the caller before using the call's result, without
the caller's rank or child sum. Keep the selected values in that world.
For example, a comparison between two captures still constrains them,
even if neither has a known constant bound. Generalize the remaining
parameters to fresh values and assume only their selected facts A.
A fact about a folded call may use both kinds of parameters.

Cut the graph at the entry and at every member still on a cycle after
removing the entry. Check each cut point in its own copy of the snapshot.
Only the entry gets A. Between cuts, execute the acyclic calls on actual
arguments. For example, a guard on every list element can justify a
test in the second member of a mutually recursive traversal. At a cut,
check A if returning to the entry, then represent the result as a
folded call under rule 4. Thus an independently proved length bound
can still justify an assertion after the call. The safety premise
alone implies no result property. The surrounding obligations and
strict decrease checks still apply.
These premises prove safety simultaneously by well-founded induction.
The conclusion is local to this caller. Neither it nor any nested lemma
from the attempt is published to another caller.

If induction fails, the first visit may have stronger facts than later
ones. Check it once on the actual arguments with the ordinary verification
rules, including checks at every call it makes. A comparison against the
empty list can justify taking the head of an initial accumulator, while
a nonempty update justifies subsequent visits. An empty update fails.
The unfolding stack prevents repeating this retry on the same path.
An exhausted statement budget cannot justify either proof.

Verify the body under A. On a smaller invocation establish A again before
using P. For each return prove P. Well-founded induction then proves
the candidate. For a caller-dependent safety check the conclusion is
simply that the body's obligations hold. If a recursive edge breaks a
hypothesis, discard the attempted proof and retry from fresh arguments
with that hypothesis removed. The new statement is stronger because it
applies to more inputs. Each retry removes at least one fact, so there
are finitely many retries. Only the final successful proof can justify
the original use.

For arithmetic goals, evaluating a comparison may split the world and
leave only zero or one. The fallback starts from the world before that
split. It takes the value computation of the predicate and maps each
free variable to the folded result or to an argument position by resolved
symbolic identity. Matching lengths alone would be insufficient. A missing
binding disqualifies the candidate. Constants in the expression stay fixed.
The cache key includes both the expression and the binding map.

At an induction edge substitute the child arguments and its result.
At a return substitute the current invocation's arguments and returned
value. Thus a changing accumulator is rebound on every edge. The predicate
itself runs without the candidate hypothesis. Replay admits core operations
and the total prelude function `length`. The original verification pass
remains responsible for obligations inside the predicate. In particular,
proving its value nonzero cannot cancel a nested failure. The fallback
does not start another expression induction inside an active lemma.

In [Surface.Prove](../src/Surface/Prove.hs), a provisional lemma is
available during the attempt. Nested results can depend on it. Restoring
the incoming cache before publishing the outcome prevents such results
escaping an abandoned attempt. When retrying with fewer hypotheses,
the abandoned candidate is marked failed until the retry finishes.
Even if no other obligation failed, a mutual call back to that candidate
must produce a diagnostic. Recursive edges check the hypotheses without
using the conclusion to prove them. The detailed correspondence of recursive
cache hits, specialization, and caller-specific retries to the induction
premises remains an implementation assumption.

## Evidence and scope

Run `cabal test --offline` for the surface regressions. The cases
`bad_add_overflow`, `bad_nested_annotation`, and `bad_erased_call`
reproduce false acceptances found in the audit. `bad_proof_cycle` and
`bad_branch_fact` check proof-only recursion and branch isolation.

Run `cabal test --offline obligation-test`.
The generator combines eight guards, ten expressions and eight goals,
plus 24 map cases. It runs accepted programs with obligations intact on
all pairs of trees through three nodes and numerals 4, 7 and 8. A rejection
may be conservative. These checks do not measure completeness.

The acceptance floor of §12.2 is a separate question. Bounded search,
loss of shape information, the finite arithmetic procedure and restricted
lemma templates can all prevent successful derivations. Neither the
soundness argument nor these tests establish full coverage of that floor.
