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

If this attempt fails or runs out of statements, discard its entire
state and repeat with the original proof prefix and exact
branching. Both attempts start with the same completed instance proofs,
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
a useful symbolic case split. If the reduced proof fails, exhausts its
budget or misses the linear sum bound, retry the original body from
the same incoming lemma cache with a fresh world and budgets. Select
one complete result. If only the reduced attempt succeeds, it supplies
its own linearity evidence. A failed retry supplies none.

The entry block also discards its result during verification. After
computing the final set of caller-dependent instances, scan both arms
of every entry conditional for a remaining goal. These include calls
to those instances, failure and decrease statements, and obligations
outside the positive-literal rule above. An assumption only supplies
facts to other checks. Recursively scan its computation for goals even
when its value is unused. If the scan finds a goal, run the ordinary
main proof and retry described above with all assumptions available.
Otherwise there is nothing to establish in the entry block. Independent
instance failures still reject the program and the full graph still
goes through termination checking.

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

### Additive spine lengths

For some calls the length of the result's right spine equals the sum
of the argument spine lengths. For example, a loop that moves one cell
from a list to an accumulator preserves this sum on every iteration
and returns the accumulator when the list is empty.

The [prover](../src/Surface/Prove.hs) tries this equation once per
instance, on demand. Check it independently of the Boolean summaries.
A loop that replaces the accumulator with a singleton can satisfy every
nonzero implication and still lose cells. Conversely, the equation can
hold for a function like `length` whose arithmetic the Boolean rules
treat as unknown.

Check the erased body in a fresh world with arbitrary tree parameters.
Require all free names to be parameters. Disable unfolding and Boolean
summaries, and give only direct self-calls the candidate equation.
The ordinary symbolic evaluator must establish both inequalities on
every feasible return. An empty set of outcomes or exhaustion of the
separate 512-statement budget discards the candidate.

Induction on the height of a successful evaluation justifies the
hypothesis at each self-call. The result remains an unknown tree with
one extra linear equality. In particular, nothing follows about the
contents of its head. Ordinary call-site and termination checks still
apply.

### An unconditionally empty result

If the sum equation fails, check whether the result always has
length zero. Start with arbitrary parameters and give each direct
self-call the same zero-length result. For other calls allow only
independently proved sum equations. As above, require at least one
feasible return and check every return within the separate budget.

For example, after specialization `filter (\_ -> False)` returns
zero on an empty list and the recursive result on a cons. Induction
on successful evaluation height gives zero in both cases. The
hypothesis applies only to the recursive result. Returning the tail
directly would fail the check because it may still have cells.
The ordinary verifier still checks the predicate's obligations.

### Bounding an argument from the result

When neither unconditional claim succeeds, check each argument
independently. Let a be its spine length and r the result length.
Try these inequalities in order, keeping the first one proved.

| Claim | Consequence for a caller |
| --- | --- |
| `r <= a` | A result with at least n cells requires at least n input cells. |
| `a + r >= 1` | A zero result requires a nonempty argument. |

Check the erased body on arbitrary parameters using the same budget
and induction as for the sum equation. Only direct self-calls may
use the candidate inequality, at the same argument position. Other
callees may use independently checked sum equations. Require at least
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

If neither inequality is proved for position k, try a weaker form
of the first. If argument k is zero, the result is zero.
This needs independent evidence. A
nonzero argument implying a nonzero result does not establish it.

Use the same bounded check on the erased body, fixing only parameter
k to zero. On a direct self-call the hypothesis supplies a zero
result length only after proving that the new argument at k is zero.
For other callees use only independently checked sum equations.
For example, in `concatMap (\_ -> [])`, the recursive result is empty
by induction and the sum equation for `append` gives zero for
`append [] result`. No emptiness proof depends on another proposed
emptiness proof.

Require at least one feasible return and prove length zero on every
return within the separate budget. The same induction on successful
evaluation height applies. At a call with argument k known to be
empty, the result length is at most zero and hence zero. The source
obligations of the callback still have to hold.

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
the enclosing invocation's children. See the
[measure counterexample](../experiments/caller-facts/README.md#why-safety-and-fuel-need-separate-passes).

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
requested property of the arguments and result. The candidate statement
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
Otherwise double the candidate bound from one until it fails, then
bisect the interval. Each live world has a feasible assignment with a
finite length, so some candidate must fail. Given the resulting
minimum n (zero if nonemptiness is unknown), check once whether the
length is also at most n. Keep that upper bound only if proved.
Together the two bounds give an exact length without specifying
any element.

Equal actual arguments may give rise to separate facts at different
positions. Check each bound at each position on every recursive call.
Replacing a two-cell accumulator with a singleton preserves nonemptiness
and the upper bound of two. Prepending a cell instead breaks only the
upper bound. An unchanged capture can retain its exact length in either
case.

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

If the caller-dependent safety proof fails, a guard can still supply
length bounds even when some of its inputs have no argument position
in the candidate. For example, a failed comparison of a list with
`[]` proves a lower bound of one on the list. A callback that receives
the list need never receive the empty literal.

Replay each folded call with a known zero or nonzero result and a
shared argument in a separate copy of the caller's world. Disable
the candidate hypothesis. The original call retains its own safety
checks. During replay the selected instance can unfold with just one
known inspected argument. The ordinary progress and budget checks
still apply. Waking suspended calls keeps the original unfolding rule.

Unify the recomputed result with the recorded result. Every concrete
execution consistent with the caller must occur in a surviving branch,
since both computations denote the same call. Keep only argument
length bounds recorded in every surviving branch. Take no bounds from
an empty set of branches or an exhausted statement budget. Discard the
branch worlds. Bounds established independently from the same caller
can be conjoined. Retry with the additional bounds only if the facts
changed. As with all other facts, a recursive edge must establish them
again on its actual arguments.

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

Run `cabal exec --offline -- runghc -iexperiments experiments/ObligationChecks.hs`.
The generator combines eight guards, ten expressions and eight goals,
plus 24 map cases. It runs accepted programs with obligations intact on
all pairs of trees through three nodes and numerals 4, 7 and 8. In this
run 131 of 664 compiled and all 18,864 executions passed. A rejection
may be conservative. These checks do not measure completeness.

The acceptance floor of §12.2 is a separate question. Bounded search,
loss of shape information, the finite arithmetic procedure and restricted
lemma templates can all prevent successful derivations. Neither the
soundness argument nor these tests establish full coverage of that floor.
