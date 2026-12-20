# Would lowering predicates to Core simplify Prove?

Keep verification before erasure. [First-order blocks](../src/Surface/IR.hs)
already have names for the values, calls and assumptions that proofs relate.
The [loop experiment](#lowering-recursion-before-proving-it) suggests a
further lowering that preserves those names while making invariants explicit.
The [self-hosted prototype](proof-core/README.md) tests that boundary in
newlang on guarded list recursion, from the bootstrap resolver through
executable Core.

## Which program would we lower?

Consider these two versions of the same step.

```haskell
step ((a,_), (s,_)) = (s, assert (\x -> x < x + 1) a)
step ((a,_), (s,_)) = (s, assert (\x -> x < x) a)
```

The seed accepted the first and rejected the second. I checked the erased
blocks of both. Each returns `(s,a)`. Even a perfect analyzer of that output
couldn't distinguish the two promises.

We could instead lower a separate check before erasure. For a recursive
function, a useful check would cover **one invocation**, taking arbitrary
child results subject to proved contracts. For example, in
[spread](../test/cases/ok_split.surface), we need to prove that each child
rank decreases and that the two ranks sum to at most the parent for linear
fuel. Neither question needs the result of running the loop.
[Fuel planning](../src/Surface/Lower.hs) already consumes the sum proof.
Using a conservative fuel bound would still require justifying descent.

The separate translation would need to preserve the guards on each call,
check preconditions and descent before assuming postconditions, and keep
[proof-only recursion](../test/cases/bad_proof_cycle.surface) visible. These
are the distinctions the current statements express. The earlier
[proof IR study](proof-ir/README.md) found that most of the work moved
into the translator even with a target designed for proofs.

## How much of the existing Core analysis can we reuse?

I compared [alwaysPositive](../src/Surface/Prove.hs) with the abstract
interpreter from [Core.Symbolic](../src/Core/Symbolic.hs) in a temporary
build at `8c012a2` with the working tree's self-hosting sources. For each
`SOblig` in the entry and instance bodies, including nested blocks, I
used the seed's `plain` test to exclude predicates containing calls or
proof statements. Each remaining predicate became a separate Core term
using the expression cases of `Surface.Lower`, `optE`, `compileE` and
`simplify`. Free variables were distinct projections from an unknown
input. Neither check saw enclosing assumptions.

| Workload | Both proved nonzero | Neither settled | Excluded | Disagreements |
| --- | ---: | ---: | ---: | ---: |
| Five self-hosting entry programs | 1,859 | 0 | 14 | 0 |
| 55 positive fixtures and seven examples, entries only | 289 | 13 | 14 | 0 |
| Main test suite, 1,010 calls to `prove` | 1,702 | 172 | 59 | 0 |

The rows overlap. Counts are predicate occurrences, including repeats.
The last row includes interface proofs and negative cases. The seed
decided every verification and the suite passed. This measures a local
shortcut only. Decreases, unreachable branches and induction are outside
the comparison.

## A useful distinction

Core can prove `0 < 1 + x` where the literal-leaf shortcut gives up.
Even given a numeral, its cost analysis loses the relationship between
`x` and `x + 1`. To reproduce, run from the repository root after
`cabal build --offline lib:newlang`.

```sh
cabal exec --offline -- ghci -ignore-dot-ghci -v0 -XGHC2021 -package=newlang src/Core/Symbolic.hs <<'EOF'
import Core.Library
import Core.Opt
let check t = fmap zero (evalStateT (interpret (simplify t) (Number 0 Nothing)) 500000)
let lt a b = Pair a b >>> ltT
let add a b = Pair a b >>> addT
mapM_ (print . check) [lt Zero (add one Id), lt Id (add Id one), lt Id Id]
EOF
```

The zero test returns `Right (Just False)`, then `Right Nothing` twice.
The full seed prover handles both true inequalities by retaining the
same linear variable for both uses of the input. A stronger Core
interpreter could do that too. It would still need the arithmetic
and path facts that account for much of the work in the seed.

## Lowering recursion before proving it

The first experiment asked how to evaluate a predicate. Several
[self-hosting failures](../docs/self-hosting.md#capturing-a-guarded-list-in-a-fold)
arise earlier, when deciding which facts the predicate can see.
Here is a new example at `8c012a2`.

```haskell
step ((a,b),(s,i)) =
  if a < b then (s,map (\_ -> assert (\x -> x < b) a) (forest s)) else (s,[])
```

The seed accepts the assertion directly in the branch. The specialized
call is `map(b,a,s)` and the recursive call is `map(b,a,tail s)`. The
prover starts induction in a fresh world. Its argument facts can describe
each numeral, but lose `a < b`. The very same thing happens to the shape
of a captured tree's first child. Giving argument facts another comparison
case would still lose the child.

[LoopCaptures.hs](LoopCaptures.hs) lowers these examples to nonrecursive
safety checks using the existing proof statements. A position is fixed
if every self-call forwards that exact formal at that position. Keep
those bindings in the caller's scope. Give every changing parameter
and recursive result its own arbitrary tree. Check one body under those
bindings. This asks whether **every** iteration is safe under the same
external conditions. No new arithmetic or shape rules are involved.

```sh
cabal exec --offline -- runghc -Wall -package=newlang experiments/LoopCaptures.hs
```

* At `8c012a2` the seed misses three safe captures involving an inequality, its
  arithmetic consequence and a nested projection. The new check gets all
  three. It also handles a singleton and a capture that initially aliases
  the advancing list.
* Generalizing the list at entry loses the fact that an empty list
  never invokes its callback. Checking the actual entry first and placing
  the general check at the recursive edge recovers this case.
* Checking the entry alone incorrectly accepts both changing accumulators.
  The original IR interpreter finds failures on 4 and 12 of 49 boundaries
  respectively. Both versions with an arbitrary state reject them and
  the weak guard.
* The seed proves that starting at 1 and adding 1 preserves positivity.
  Both arbitrary-state versions miss it. This is a genuine loop invariant
  to establish at entry and preserve on every edge.

The first ten cases cover one uncontracted, structurally recursive traversal per
program. It makes no claim about termination, fuel, returned values or
mutual recursion. Its synthetic programs are only queries to `prove`.
Only the original IR was executed, on 49 boundaries per example.

### The integrated pass

[Surface.Transition](../src/Surface/Transition.hs) projects a specialized
recursive group onto calls, branches with shared continuations, proof
blocks and returns. It retains argument identities and subtree origins.
Two questions use the same incoming edges and the same search for one
parameter per member.

* Which values pass unchanged through every edge, possibly at different
  positions in different members?
* Which parameters receive strict subtrees on every edge?

The first question gives the environment of the loop. All other
parameters are state. The second gives structural descent candidates.
[Termination](../src/Surface/Termination.hs) also uses the branch structure
to distinguish alternatives from calls that can execute together.

[Prove](../src/Surface/Prove.hs) still evaluates guards and data in the
original blocks. In a caller-dependent proof, it keeps the environment
in the caller's world. Facts about changing state must hold initially
and on every edge back to the entry. This replaces the special retry
that [replayed guards](guard-replay/README.md) to extract lengths.
[Rule 6](../proofs/obligations.md#rule-6) describes the scope and cache
rules. The [regression tests](../test/Main.hs) include three cases that
changed the design during integration.

1. A comparison against `[]` can protect the initial accumulator. An
   update that always builds a pair then protects the rest. If induction
   from the initial facts fails, checking the first invocation separately
   lets the recursive edges establish the invariant. Resetting the
   accumulator to `[]` still fails.
2. Generalizing every member of an alternating traversal loses an `all`
   guard on the tail passed from `even` to `odd`. Cutting at the entry
   preserves actual arguments between cuts. Any cycles remaining after
   removing the entry require additional cuts.
3. Giving each child a completely unknown result loses an independently
   proved spine bound needed *after* the call. Use the existing folded
   result summaries at a cut, even when induction handles safety.

The integrated seed passes all ten cases. The second part of the probe
combines six guards, six assertions and 28 pairs of updates, one per
branch of a recursive function. Of the 1,008 programs, the interpreter
found failures in 680 on the original set of 676 inputs. The first version using
fixed environments accepted all 55 programs accepted at `8c012a2`
and nine more. In each new success both branches forward both values
unchanged.

In a separate comparison with `8c012a2` on the working tree's fixtures,
examples and five self-hosting entries, 85 of 104 files reached the
prover. The failure sets and exact sets of instances qualifying for
linear fuel agreed for all 85. For the 67 successful checks I also
compared every reachable recursive group after erasure. Members,
selected parameter positions and fuel classifications agreed.

### Relationships between changing arguments

```haskell
step ((a,b),(s,i)) =
  let f x y [] = []
      f x y (_:zs) = assert (\_ -> x < y) x : f (x+1) (y+1) zs
  in if a < b then (s,f a b (forest s)) else (s,[])
```

The first version lost the ordering at the loop header. Even starting
at 0 and 1 failed. The initial upper bounds stop holding on the first
edge. A useful invariant is the linear inequality `y - x - 1 >= 0`.
Substituting the updates gives the very same inequality.

| Candidate source | Accepted out of 1,008 | Accepted with a failing input |
| --- | ---: | ---: |
| Fixed environment and individual bounds | 64 | 0 |
| Bounds on all pairwise differences | 152 | 0 |
| Linear inequalities observed on return paths | 147 | 0 |
| Observed inequalities and their reverse directions | 152 | 0 |

The last variant and the all-pairs variant accepted exactly the same
programs here. All five differences in the third row involved swapping
arguments. The body checks `x <= y`, but the guard gives `x == y`.
Swapping preserves equality. Trying both directions lets the prover
discover that stronger invariant. It checks each direction separately
at entry and on every edge. The 176 remaining rejections without a
witness in this sample motivated the [boundary size experiment](#boundary-sizes).

I kept the last variant. It also handles `2*x < y` under the update
`(x+1,y+2)`. It avoids proposing a bound for every pair in a wide
loop. I tried 20 counters starting at `a+1` through `a+20`, advancing
each by one while asserting only that the first stays positive. A
local warmed-up `compileLoaded` run including parsing and loading took
about 0.82 CPU seconds with all pairs and 0.006 with observed comparisons.

The [implementation](../src/Surface/Prove.hs) uses the constraints left
by the initial verification, including a failed one, solely to suggest
expressions over parameter positions. [Rule 6](../proofs/obligations.md#rule-6)
explains how each expression earns its use. Constraints involving a local
temporary are skipped. A useful invariant may never appear on a return
path, so this remains an incomplete search.

### Boundary sizes

The state `[1,1,0]` has five nodes. With a six-node input, the
counters start at 5 and 6. The first two heads are pairs, so a loop
that increments only the first counter on that branch reaches the
third visit with 7 and 6. This single boundary refutes six more
programs. Adding that state to the probe's tree set gives 729 input
pairs and 686 refutations.

The remaining 170 cases all benefit from knowing that a visit to a
nonempty state implies a positive state count. As a control I added
`a > 0` to the guard on entry to the traversal. This changes no result
because the traversal on an empty state immediately returns `[]`.
All 170 passed. Supplying just `spine s <= a` and `spine i <= b` in
the prover gave the same improvement without changing the source.

That simpler rule misses the converse. A positive count justifies
`head (forest s)`, and the first child's spine must be shorter than
the count of the parent. [Tracking counts through matches](../proofs/obligations.md#boundary-sizes)
also lets stream invariant checking and step verification use the same
equations. The third part of [LoopCaptures.hs](LoopCaptures.hs) tests
slot identity, emptiness, projection and numeral guards on trees through
five nodes plus three longer spines.

| Size reasoning | Accepted loops | Accepted size comparisons |
| --- | ---: | ---: |
| Independent size and tree inputs | 152 | — |
| Spine bounded by host count | 322 | 159 |
| Count equations and emptiness under the proposed branch | 322 | 285 |

The interpreter refutes every remaining rejection in both families,
including 1,002 size comparisons on the set of 4,624 boundaries. These
families cover only the listed guards and expressions.

Two counterexamples shaped the implementation.

* Testing emptiness before adding the proposed branch missed that
  `a+b > 0 && spine s + spine i == 0` is impossible. The two spines
  are forced empty together. The query now includes the proposed branch
  when deriving empty counts. Checking feasibility before searching for
  a minimum prevents an impossible path from making every bound succeed.
* Recording all child counts made the ten shared guards in the
  [guard study](guard-replay/README.md) take 113–141 ms locally.
  Those programs ignore both size inputs. Observing only sizes used
  in the proof brought the time back to about 8 ms.

### Result lengths with captures

[ReportOrigins.pin](../self-host/ReportOrigins.surface) builds one flag
per label. I added a length assertion to a small version of the same
computation. The self-hosted source itself needs no assertion.

```haskell
step (_, (s,i)) =
  let labels = map spine (forest s)
      used = map spine (forest i)
  in (s,assert (\n -> n == length labels) (length (map (\j -> elem j used) labels)))
```

The old sum check counted both `used` and `labels`. Even replacing
the callback with a constant capture reproduced the failure. Trying
the sum of changing arguments recovered the map example. It missed
two other cases. A right fold can forward a fixed base on every edge
and still contribute it once to the result. A traversal that prepends
two cells per visit gives its source a coefficient of two.

The fourth part of [LoopCaptures.hs](LoopCaptures.hs) varies the base
between an empty list, a singleton and a captured list. Each arm can
emit zero through three cells. The head of the input selects the arm.
For each function try all four rates in the claimed equation.

| Search | Valid equations proved out of 12 | Invalid equations accepted out of 180 |
| --- | ---: | ---: |
| Original sum and empty checks | 2 | 0 |
| Also try the sum of changing arguments | 3 | 0 |
| Infer coefficients and check by induction | 12 | 0 |

The interpreter found a failing input for each invalid equation among
81 boundaries. The probes used for inference never take the nonempty
head branch. This makes the example a useful check that the
[inductive proof](../proofs/obligations.md#affine-spine-lengths)
really checks the other arm. A separate test for `concatMap (\x -> [x,i])`
needed five unfoldings to reach the end of the nested append on a
singleton. I allowed eight per probe. Longer computations can still
miss useful equations. Checking an equation never unfolds a call.

I also inspected the claims themselves on the 256
[generated loops](shape-inference/Fixtures.hs), independent of any
assertion in the caller. The prover produced 193 exact equations and
11 single-argument relations. I evaluated each claim on the argument
and result lengths from the IR interpreter on 144 inputs per loop.
All held on that sample.

The new search adds a bounded traversal of parameter positions for a
self-hosted prover. It reuses the symbolic evaluator, linear expressions
and simultaneous substitution already used for loop invariants. One
table holds both exact equations and single-argument relations. Building
it in callee-first order keeps unproved claims out of other groups.

### Assumptions in a body with no goals

Timing the alternatives exposed a larger cost in the existing prover.
In the specialization of [TreeFold.walk](../self-host/TreeFold.surface)
for `CoreMain`, slicing left 2,486 statements including five assumptions
and no remaining checks. Exploring branches just to learn facts that
nothing would use took about four CPU seconds locally. The entry proof
already had a [scan for verification duties](../proofs/obligations.md).
Applying it to function bodies also skips that work. The scan inspects
the code inside each assumption and runs again on subsequent passes,
when a previously independent callee may need caller facts.

I timed repeated proof of the 85 elaborated programs above with GHC
9.12.4, `-O1` and a 64 MiB nursery. Each batch reread the programs
through an IORef and forced the failure counts and linear-fuel set sizes.
The second fastest of four batches took about 10.6 CPU seconds and
allocated 71,017 MiB before extending the scan. With the scan the old
length checks took 0.38 seconds and 364 MiB, and the new ones took
0.39 seconds and 366 MiB. The large saving came from skipping bodies
with no goals. Re-elaboration of the fixtures, examples and five
self-hosting entries produced identical serialized programs, failure
sets and linear-fuel decisions for all 85.

### Lengths across a recursive group

Splitting a list copy into two identical functions that alternate on
successive cells lost the length equation. The first check could use
its own equation on a self-call, but the call was now to the second
function. A more revealing example emits zero or two cells.

```haskell
step (_, (s,i)) =
  let f [] = []
      f (_:xs) = g xs
      g [] = []
      g (x:xs) = if isPair x then x:g xs else x:x:f xs
  in (s,assert (\n -> n <= spine s) (length (f (forest s))))
```

Calling g on a singleton can return two cells. Calling f on any list
returns at most as many cells as it received. The two inductive bounds
are `r <= a` for f and `r <= a+1` for g. Replacing `x:g xs` with
`x:x:g xs` breaks the assertion on `[0,1,0]`.

The final part of [LoopCaptures.hs](LoopCaptures.hs) varies each
of four output counts from zero through two. It tests equality, an
upper bound and a lower bound against the input length. In the first
family both branches of g call f. In the second, g calls itself on
a nonempty head. The interpreter tried lists through length five with
elements 0 and 1, stopping on the first failure. It refuted 406 of
the 486 assertions. No variant accepted one of those 406.

| Proof search | Alternating, out of 43 | Inner cycle, out of 37 |
| --- | ---: | ---: |
| Direct self-call hypotheses only | 0 | 0 |
| Follow calls up to the next loop header | 43 | 0 |
| Check all exact equations together, fall back to independent bounds | 5 | 5 |
| Joint equations and bounds without offsets | 33 | 33 |
| Joint equations and bounds with offsets | 43 | 37 |

Following calls worked until the cycle inside g forced another cut.
Joint bounds let each function rely on the other even at that cut.
Allowing a different offset for each member recovered the cases
where one step compensates for another. The [group proof](../proofs/obligations.md#mutually-recursive-results)
rechecks every remaining claim after a failure. The
[tests](../test/Main.hs) cover an equation that initially passes
only because a peer has an invalid equation, a permutation of two
arguments with different coefficients, and a three-member cycle
that needs offsets zero, one and two.

I tried the joint search on single functions too. Checking all
parameter bounds together increased the 85-program batch from 0.38
to 13.17 CPU seconds and allocated 84,826 MiB. The integrated version
keeps independent checks for a single function. Repeating the comparison
gave 0.410 seconds and 366 MiB before the change and 0.412 seconds and
368 MiB after it. The serialized programs, failures and linear-fuel
sets still agreed. None of the five self-hosting entries contained
a group with several members, so this timing measures overhead on
ordinary calls. Large mutually recursive groups can still be expensive.

### What should wake a call?

The [recursive Boolean postcondition](../docs/self-hosting.md#slow-check-of-a-recursive-boolean-postcondition)
made the prover unfold the same one-cell pattern repeatedly. A call
blocked inside an unfolding became eligible as soon as the enclosing
call returned. The next binding could be unrelated to its arguments.

I first saved the unfolding limits on every suspended call and kept
the tighter limit for each function at resumption. This fixed the
timeout but broke [a guard over alternating calls](prover-demand/Caller.surface).
The first match exposes a cell to `all`. The second match exposes
another cell, where `odd` needs the guard on its head. The saved
limit prevented `all` from following that second match.

The simpler [rule](../proofs/obligations.md#resuming-folded-calls)
uses the arguments already stored for sharing. Only reconsider a
call whose arguments have changed. A single scan records refinements
until it finds work, then starts over in the resulting world.
The direct and mutually recursive examples both went from exceeding
three seconds to about 0.13 seconds in a fresh process. The
[tests](../test/Main.hs) also reject a false base case and check
[a proof that needs resumption](prover-demand/Refine.surface).

### How much search does the self-hosted compiler need?

Run `sh experiments/prover-demand/run.sh` from the repository root.
The [experiment](prover-demand/search.patch) builds a temporary compiler
that compares four searches at each invocation of `prove`. The full
verifier still decides what reaches the next phase. Checking only the
five elaborated entries would miss 451 checks of promises, including
the prelude, laws and module constants. Repeated checks of imported
modules count once per invocation.

**Standalone** verifies every instance independently. It keeps explicit
contracts, arithmetic, case splitting, unfolding, result sharing and
measure checks. It omits inferred shape and spine claims, both searches
for induction lemmas and retries that use facts from the caller.
An independent failure rejects the program. Each other column removes
one more feature from that baseline. **Ground only** requires fully
concrete arguments for unfolding. **No wake** skips the scan after
binding an unknown. **No sharing** gives repeated folded calls separate
results.

| Input | Checks | Standalone misses | Ground only | No wake | No sharing |
| --- | ---: | ---: | ---: | ---: | ---: |
| Prelude | 119 | 0 | 10 | 0 | 8 |
| Main | 18 | 0 | 0 | 0 | 0 |
| ResolveMain | 52 | 0 | 0 | 0 | 0 |
| TypeMain | 72 | 0 | 4 | 0 | 4 |
| CoreMain | 84 | 0 | 5 | 0 | 5 |
| ReportMain | 111 | 0 | 9 | 0 | 9 |
| **Total** | **456** | **0** | **28** | **0** | **26** |
| [Caller](prover-demand/Caller.surface) | 1 | 1 | 1 | 1 | 1 |
| [Refine](prover-demand/Refine.surface) | 1 | 0 | 0 | 1 | 0 |

Every difference was a rejection. All successful comparisons gave
the same set of instances eligible for linear fuel. For example,
`Prelude.filter` needs both sharing and unfolding on a visible cell.
The law `singletonLength` needs that unfolding even when repeated
calls share a result.

For the first self-hosted verifier I would start with the standalone
rules and a table from calls to results. It can leave an unknown call
folded for the rest of the branch. The two controls show why the seed
still needs caller facts and resumption. This measures the current
bootstrap workload. It says nothing about whether a future prover
written in newlang will itself fit that subset.

The [primitive recursor experiment](recursors/README.md) tests a
further reduction. It replaces self-calls on an immediate tail with
uses of the preceding answer and compares independent body proofs and
exact length equations on the same specializations.

### A direct attempt in the seed

The seed already checks each instance independently before it tries
caller facts. It used to start inferring result lengths as soon as a
call stayed folded, even if the proof only needed two occurrences of
the same call to agree. The [direct attempt](../src/Surface/Prove.hs)
keeps sharing, unfolding and resumption. It skips inferred shape and
length facts and both induction searches. Caller-dependent proofs
continue to use the full verifier.

I recorded the 456 programs entering `prove` during the experiment
above and replayed them in memory. Of 150 reduced blocks that reached
symbolic execution, 140 passed directly. The ten retries were all
prelude laws, including `excludedMiddle`. The standalone experiment
also has access to the unsliced retry with exact branches. The seed
limits the direct attempt to 4,096 statements per block. The longest
success here used 2,681. This limit bounds the extra search when a
missing fact would allow many more cases. A miss leaves the ordinary
400,000-statement budget intact.

| Inputs | Previous CPU seconds | Direct first | Previous allocation | Direct first |
| --- | ---: | ---: | ---: | ---: |
| 456 self-hosting checks | 1.086 | 0.730 | 1,253 MiB | 206 MiB |
| 85 elaborated programs | 0.378 | 0.358 | 349 MiB | 95 MiB |

These are median CPU times from three runs with GHC 9.12.4, `-O1`
and a 16 MiB nursery. Each run reread the programs through an
`IORef` and forced failure counts and linear set sizes. The timings
exclude loading, elaboration, termination checking and code generation.
The two batches overlap. All decisions and linear sets agreed.
On the 85 programs, re-elaboration also preserved the serialized
programs and diagnostics.

Two [regressions](../test/Main.hs) explain the retry order.

* Jumping straight to the original bindings after a miss exhausted
  the case budget on 32 independent flags. Keeping intervals for the
  flags while inferring the length of a mapped list proves both
  conjuncts. Retry the same slice first.
* With `k = length (map f xs)`, the guard `k < n && length xs > 0`
  suffices to show that calls on `k` and `n - length xs` both decrease.
  Their sum needs the length equation. Retry a missing linear bound
  even after proving safety. Adding one to `k` still triggers the
  exponential fuel warning.

### Cost and remaining boundaries

The new pass adds code overall. A self-hosted implementation needs a
projection of calls and a graph search, plus distinct scopes for local
safety and reusable lemmas. It can share the parameter search with
termination and omit the guard replay heuristic. The executable IR,
fuel planner and Core representation are unchanged. The seed invalidates
its proof, specialization and prelude caches.

The projection omits ordinary computations, so it cannot run alone.
Arithmetic and subtree provenance remain separate. For example, the
[computed threshold](../docs/self-hosting.md#descent-under-a-positive-computed-bound)
case required a transfer rule in descent. Knowing `length xs >= n + 1`
establishes a cell, while the call still has to pass a strict child.
Local proofs can revisit a body for different callers. State facts at
cuts other than the chosen entry are still conservative. An extension
to infer invariants there should first demonstrate a missed example.
