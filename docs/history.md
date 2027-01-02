# Experiments and decisions

This page records what was tried, what it cost and why it was kept or
dropped. The [compiler guide](compiler.md) and the pages it links to describe
the current design. Benchmarks of generated code have a
[log of their own](../bench/native/EXPERIMENTS.md).

Entries keep the numbers and names of their time. Files that no longer exist
are in the Git history. Timings are local runs, usually on a machine that was
doing other work, so compare them only within one entry.

- [One compiler, one prover](#one-compiler-one-prover)
- [Incremental compilation](#incremental-compilation)
- [The verifier](#the-verifier)
- [Native code](#native-code)

## One compiler, one prover

### Moving the CLI off the Haskell seed

Keeping the seed for incremental checks would leave two compilers
deciding which programs pass. The host caches successful bundle replies
and [dependency checks](#dropping-the-unit-cache). The self-hosted
compiler determines import order and which proofs must hold.

A single local timing of `telomare check examples/hello.tel` on x86-64
Linux during the migration took 0.18 seconds with the previous seed
and 5.66 seconds with the embedded compiler. With `--store DIR` the
first run took 6.21 seconds and the repeat took 0.50 seconds. These
measurements include process startup and source loading. They illustrate
the cold-check regression and are machine dependent.

Terminal startup and C binding generation each need a schema and code.
A separate request for each repeated verification and made it possible
to read two revisions of the sources. One request now returns both from
the same verified program.

### Retiring the Haskell checker and prover

Until December 2026 `src/Surface` held a second implementation in Haskell:
a type checker, a descent analysis and a prover. The CLI no longer used it.
It served as the reference for differential tests, and the proof documents
described its rules rather than those of the prover that ships.

A design review compared the two on about 1,100 generated programs. The
Haskell prover accepted 66 correct programs that the shipped one rejects. On
programs with many independent choices it took exponential time where the
shipped one does not. So neither was a specification of the other, and tests
needed a table of known differences.

What the reference did catch were *false* acceptances. A second prover is an
expensive way to find those. An interpreter that runs the accepted program
and checks each obligation finds them too, and it is 360 lines instead of
6,900. We kept the generated programs with a recorded verdict
([corpus](../test/corpus)) and wrote the [interpreter](../test/oracle/Oracle.hs).

Its strongest ideas are worth remembering, since each could close some of
the 66 gaps:

* **Suffixes.** It proved that a result lies on the right spine of an
  argument, and so accepted recursion on `drop n xs` or `dropWhile p xs`. The
  shipped verifier only compares lengths.
* **Linear loop invariants.** It took the inequalities that held at each
  return of a failed attempt as candidates, dropped those that a recursive
  call broke, and tried again.
* **Coefficients.** It ran a function on arguments of length 0 and 1 to guess
  an equation such as L(result) = 1 + 2·L(x) + L(y), then proved it.
* **Boundary sizes.** It related the sizes that `step` receives to the trees.

### Deleting the first self-hosted front end

Nine modules (`Resolve`, `Elaborate`, `TypeCheck`, `Obligations`, `ProofCore`
and others) checked a single file with fixed types. They were the first
experiment with a compiler in Telomare. BuildMain never imported them, and
its tests had to be kept running.

## Incremental compilation

### Dropping the unit cache

The store used to keep intermediate results too: the inferred types and the
proofs of each module, specialized programs, verifier results, lowered bodies
and machine code. The host interpreted the embedded compiler and watched for
calls to six functions that marked these *units*. It looked each call up by
its arguments. A native compiler has no such calls, so it could not use them.

Checking the compiler's own sources, in seconds:

| Run | Embedded | Native |
| --- | ---: | ---: |
| No store | 259 | 4.3 |
| Warm store, one line changed | 224 | 4.3 |
| Warm store, nothing changed | 0.7 | 0.7 |

For a small program the embedded compiler took 3.0 seconds, 2.4 with a warm
store after an edit, and the native one 0.07. When the CLI began to use a native
compiler by default, units only served platforms without one, and saved them
little. They cost about 350 lines with their tests, constrained how the compiler could be
written, and needed tests for stale results. We removed them in December 2026.
The generated code of every example stayed the same.

The sections below describe experiments with units. The definition IDs and the
shared prefix of [tests](store.md#content-addressed-tests) are still in use.

### Identifying definitions

The [graph query](store.md#inspect-definition-identities) lets us measure
the effect of a source edit before choosing a cache policy. Compare
`telomare graph` on `src/BuildMain.tel` and `edited-src/BuildMain.tel`
under the rebuild directory. The latter changes diagnostic 90 to 190 in
`Ranks.selectRanks`. In the first experiment, 16 of 1,404 definition IDs
changed. Following incoming references from the edited definition reached
exactly those 16 nodes, including `step`. The existing bundle key changes
for the whole request.

The graph also gave the same ID to `Parser.applyTwo` and `Providers.binary`.
They construct the same syntax with different parameter names. Comparing
specialized code alone would miss this relationship when the two helpers
are inlined into different callers. The graph measures potential reuse.
Both runs still perform inference and verification for the bundle.

The first consumer is [test compilation](store.md#content-addressed-tests).
In the first version, planning and compiling missing images used
separate requests. A combined request helped an empty store, but
changing `Counts.tally` still checked the same bundle twice.

The [embedded interpreter](../runtime/hs/Runtime/Image.hs) now fixes the
input and leaves state open. The compiler reads the selection from state
only after checking the bundle. The interpreter evaluates the shared
prefix of the entry block once, including calls into the compiler. At
the first use of state or its size, it returns a function that executes
the remainder for each selection. The host asks for the plan with empty
state and supplies the missing names in a second call. The checked world
never crosses the interpreter boundary. Reading state earlier would
reduce sharing without changing the answer.

Local timings for the three [CountTests](../examples/surface/CountTests.tel)
examples illustrate the tradeoff. These are single runs in seconds, with
different machine load between runs.

| Run | Separate requests with cold batching | Shared prefix |
| --- | ---: | ---: |
| Cache disabled | 5.7 | 4.7 |
| Fresh store | 6.5 | 5.2 |
| Exact repeat | 0.5 | 0.4 |
| Changed tally, two compiled and one reused | 11.1 | 5.2 |

The second check dominated partial hits. Building the graph still costs
time. At this point any bundle edit triggered inference and verification
of all imported modules.

As a counterexample to using hit rate as a performance measure, we tried
100 tests of `tally [i,5,7] == 3` for distinct literals `i` plus one test
of a separate helper. Editing only that helper reused 100 of 101 images.
Across three local edits the median was 7.32 seconds with the store and
7.11 seconds without it. Peak resident memory fell from roughly 640 MiB
to 483 MiB. This led us to measure checking the unchanged dependencies.

### Checking unchanged dependencies

The original cache stored two checked dependency groups. In the 101-test
experiment above, both groups and 100 test images were reused. Three
edits took a median of 3.56 seconds with that cache and 7.29 seconds
without it. A fresh store took 8.39 seconds. But editing one local
dependency invalidated the entire local group, even on a branch that
could supply no evidence to the edited module.

To measure lookup costs, I checked a diamond with `check --store`.
Both branches imported `bump x = x + 1` from Base. The entry called
one function from each branch. Three successive edits changed a literal
in the first branch. With per-module inference and the old enclosing
group cache, median host heap allocation per edit was 7.21 GB. Looking
up every verification separately took 7.65 GB. Selecting roots first
reduced that to 7.03 GB. Adding 100 unsigned helpers to the unchanged
branch gave 7.43 GB with groups and 7.19 GB with independent verification.

With signatures on both branches and 20 additional signed helpers on
the unchanged branch, one verification hit skipped 21 specialization
lookups and 21 proof lookups. The store after four checks shrank from
3.9 to 2.8 MiB. Allocation rose from 7.31 to 7.43 GB. Each verification
key still serializes the full imported definitions, including shared
ancestors. These are local GHC allocation totals from `+RTS -s`,
separate from peak memory.

### Proofs

The [query regression](../test/compiler/BuildCheck.hs) illustrates why source
size makes a poor limit for specialization. Twelve helpers each apply
the previous one twice. The resulting 4,096 increments fold to a constant.
With the old allowance of eight units per source character, adding a
comment containing 8,192 letters in an unimported file turned a work
limit into success. Counting only loaded tokens and decoded strings
fixed that case, but adding an unused function returning a string of
1,100 characters to the entry still changed the result.

The 101 small tests above gave 101 proof hits but little timing benefit.
A more demanding example used four declarations of the following form
with distinct names. Each sums seven independent indicators.

```telomare
gap a b c d e f g ensures \r -> r <= 7
gap a b c d e f g = (if a == 0 then 1 else 0) + (if b == 0 then 1 else 0) + (if c == 0 then 1 else 0) + (if d == 0 then 1 else 0) + (if e == 0 then 1 else 0) + (if f == 0 then 1 else 0) + (if g == 0 then 1 else 0)
```

With Prelude already cached, checking all four took 19.05 seconds in a
local run. Appending an unrelated definition reused all four checks in
2.81 seconds. Changing one bound to 8 reused three in 6.89 seconds.
A bound of 6 failed with diagnostic 98 both with and without the store.

### Specializations

To isolate specialization, a local experiment defined `add0 x = x + 1`
and twelve helpers, each applying its predecessor twice. Five Boolean
declarations compared `add12 i` with the expected literal for inputs
1 through 5. With Prelude cached, building all five took 7.98 seconds.
Appending an unrelated identity function reused all five in 2.64 seconds.
Changing one input and its expected result rebuilt one in 3.90 seconds.
Changing the increment in `add0` rebuilt all five in 8.04 seconds.
All four runs reused all five verifier results. Checking a Boolean
declaration does not require its value to be true.

The 101 small tests expose a limit of this approach. Swapping operands
in an early helper preserved 100 specializations. Adding operations to
the same line shifted the module-wide expression indices and rebuilt
all 101, even though 100 test images and all 101 proof results hit.
Both edits took 3.43 seconds locally. Renumbering expressions within
each binding would also require remapping their inferred requirements.
For these small declarations the extra traversal has little room to pay
for itself.

In a local run the chain above had thirteen helpers after `add0` and
a single entry returning `add13 1` with unchanged state. With Prelude
already cached, checking the entry took 5.08 seconds. Appending an
unused identity function took 2.78 seconds and reused the specialization
and verification. Changing `add0` rebuilt both in 4.90 seconds.

### Native control flow and routines

Initially each member received every preceding member's translated
blocks. Changing the first base case in a mutually recursive pair
therefore invalidated both members. Translation only prepends blocks
and never inspects the earlier ones. Starting each member with an empty
block list and appending the old blocks afterwards preserves order and
lets that edit reuse the second member. The next free label still
matters. Changing a tail call to a non-tail call can allocate a resume
block and change the labels available to the next member.

To isolate this pass, I compared object builds before and after enabling
translation caching. Both versions had warm specialization, proof and
assembly caches. Each trial appended a comment and produced identical
object bytes. These are local medians over three edits, with allocation
measured by the Haskell runtime.

| Input | Previous build | With translation cache | Change in heap allocation per build |
| --- | ---: | ---: | ---: |
| 200 bindings like `a1 = x + 1` returned as a list | 3.38 s | 3.42 s | +97 MB |
| 400 additions like `a2 = a1 + x` returning the last result | 3.79 s | 3.88 s | −25 MB |

All three bodies hit on every edit. Neither workload showed a consistent
speedup. The key includes live register sets at each site. Serializing
these sets can repeat shared subtrees when many values stay live.
Before extending this cache, measure the cost of constructing and
serializing the scheduled body on representative builds.

In a local run, the paired build of Incremental emitted eleven routines.
A subsequent single compile reused both step routines. Changing the
increment in the imported tally emitted one routine and reused one.
For [MapFib](../bench/native/MapFib.tel), cold and reused output matched
the previous compiler byte for byte in all five emission modes.

With the module check already cached, compiling MapFib's span forecast
took 4.16 seconds locally. Appending a comment twice reused all seventeen
routines in 3.68 and 3.65 seconds. Lowering, forecasting and linking still
run. Storing whole replies under request keys had duplicated the same
603,631-byte reply on every edit. With a shared reply object each edit
added a 64-byte index record, excluding filesystem overhead.

## The verifier

### Joining choices instead of following paths

The verifier used to follow every path through a function, up to a limit.
It rejected a valid postcondition on the
sum of sixteen independent indicators. Each path is short, but there
are 65,536 paths. The [native regression](../test/compiler/BuildCheck.hs)
also checks a false claim that fails only on the last path.

[Goals](../self-host/Goals.tel) no longer follows those paths. It walks
each arm of a choice on its own and the code after the choice once, with
the result joined into one unknown value. The join keeps a length on
which both arms agree, or else bounds that can be read off the two
lengths. If an arm cannot return, the facts of the other arm carry on.
A failed equality means less or greater, so nested tests would also
multiply. Only what both cases share is kept.

An obligation that fails on this first walk is retried alone. The path
lists the choices joined on the way there. The search splits the nearest
one that the obligation is computed from, or one behind a condition that
holds on its path, and walks again. Each half stops splitting as soon as
the obligation holds. The other obligations are assumed on these walks,
since each has a proof of its own. Claims, preconditions, entry
invariants, rank comparisons on recursive calls and proposed result sizes
all use this search. A size guess is often wrong, so it only splits
choices that the result is computed from. The search for nested orders
splits the choices behind the arguments of a call and restores both cases
of the conditions that lead to it.

A match with missing cases needs a proof that none of them can occur.
[Patterns](../self-host/Patterns.tel) lists them as disjoint patterns, and
the match claims each one impossible before its first row. Until December
2026 the claim came after the last row instead. It then had to rule out
every way in which all rows can fail, and rejecting a match with six rows
over four columns took over a minute. A missing case fixes the shape of
each value, so its proof has nothing to choose. It fails at once unless
the facts around the match exclude the case. For a natural it gives a
range, such as "above 3" or "5 to 8". A claim that a number differs from
every literal has two cases, less and greater, for each of them. With it,
40 clauses under `requires n < 40` used up the prover's budget. More than
256 missing cases count as a failure.

A law without parameters is run before it is proved.
[Compute](../self-host/Compute.tel) interprets the specialized program and
checks every obligation on the way, including those in proof-only code. A
run that ends is a proof by itself, for example of `sum [1,2,3] == 6`. It
stops after 32,768 steps, which is a few hundred calls. A closed constant
is run only if the prover rejects it.

The recursion follows the program, so there is no work limit or depth to
estimate. Several attempts led to this rule:

* A quick pass that treated arms without obligations as unknown, followed
  by a walk of every path, took exponential time as soon as one
  obligation needed an earlier choice. So did arms with both a check and
  a recursive call, and size guesses for functions with checks.
* Trying every remaining choice as a last resort made rejections slow. No
  program in the repository needed it. This does reject some programs that
  used to pass. The divisor `1 - (n-5)*(6-n)` is always one, but the proof
  has to compare `n` with 6. An earlier `u = if n < 6 then 1 else 2` used
  to be enough, even though the division doesn't use `u`, and removing it
  broke the proof. Now the division has to be inside such a test.
* Evaluating arms without obligations just to join their results took
  minutes on the compiler, since every operation can call the linear
  solver. The first walk only reads constant and outer results of such
  arms. A split evaluates them if necessary.
* Splitting the earliest choice first, or following the first few splits
  in a single walk, made no difference to valid programs. The latter
  doubled the time to reject some invalid ones.

With a native compiler, twelve choices of the first kind took over 40
seconds and 32 now take 0.1. Rejecting an invalid program with 32 choices
took up to four seconds in our tests. Building the compiler takes 15.2
seconds instead of 16.5. Laws that need many splits got slower, because
each split walks the whole block again. Checking
[OrderedTree](../bench/native/OrderedTree.tel) went from 0.12 to 0.33
seconds. An obligation that really depends on many choices at once can
still take exponential time. The Haskell prover followed every path until it
was retired.

### Opening a verified call

Consider the law that folding a pair equals combining the two folded
children. Evaluating only calls with fully known results loses both
children when the arguments are arbitrary. A size equation also loses
the distinction between equally long trees with different heads.

When an ordinary theorem proof and the existing spine induction both
fail, [Verify](../self-host/Verify.tel) can retry the block with
[FoldCall](../self-host/FoldCall.tel) opening one layer of previously
verified callees. A local environment maps formals and intermediate
values to caller atoms. A choice follows an arm only when the symbolic
branch analysis rules out the other arm. Unknown choices, missing
operands and the 96-task limit discard the speculative facts. The
whole call then stays opaque.

Every nested call stays opaque too. Its identity consists of its
specialized instance and the ordered list of argument roots. Copies
share a root, and projections use that root to identify the same field.
Substitution can expose a literal to a projection, so a numeral `n`
projects to zero on the left and saturated `n-1` on the right. Treating
both fields as zero incorrectly proved a two-element list was a singleton.

The retry reserves 96 registers per call above the caller's highest
binder, including both arms and proof-only code. Each task needs at most
one. The original verification walk still checks entry conditions and
recursive descent. The pending theorem never enters the callee's facts.
In [OrderedTree](../bench/native/OrderedTree.tel), this suffices to
verify the edit for an arbitrary combining function. Exchanging the
children or replacing the combining function fails the check.

On the local x86-64 rebuild the compiler executable grew from
29,871,880 to 31,793,232 bytes with this retry and the projection
changes. The proof disappears from the application. The benchmark's
step object still matched the hand-written update byte for byte.

### Repeated patterns

Matching `[k,t]` tests a tail before the outer list is known to be
nonempty. Its length is initially `max(0,n-1)`. A second match on
the same path may already know that `n > 0` and use `n-1`. Recording
only a comparison against the first length lost the connection between
the two tests.

[Symbolic](../self-host/Symbolic.tel) represents `0 < x` as a flag
on the original operand. Branching on this flag passes the truth value
through to `x`. For a saturated difference `x = a-b`, a positive test
therefore establishes both `a > b` and `x = a-b` in ordinary integer
arithmetic. A negative test allows every `a <= b`. This also handles
zero tests outside pattern matching.

Always comparing the original lengths fixed repeated matches too,
but lost a valid proof. For `t = n-1` computed before a guard, the
verifier must still establish `t < n` inside the `0 < n` branch.
The flag preserves this refinement and proves the converse bound
`1 < n` when `0 < t`. The [query tests](../test/compiler/BuildCheck.hs)
also reject a swapped payload, an inconsistent fallback and an
overly strong lower bound.

#### One constraint for a run of list tests

[Match](../self-host/Match.tel) emits a conjunction of nonempty tests
and, for an exact list, a final empty test. Splitting the negative
branch at each conjunction spends the branch budget on all the ways
the input can be too short. `SpineTest` records the original length
`n`, the number of required links `k`, the last tested length while
the prefix is open, and equations valid on success.

| Pattern | Success | Failure |
| --- | --- | --- |
| Open prefix of k links | n ≥ k | n < k |
| Exactly k links | n = k | n < k or n > k |

The first nonempty test establishes one link. Extend the run only
when the next test observes a saturated subtraction of exactly one
from the last tested length. On success that last length was positive,
so the subtraction is exact. A nonempty tail adds a required link.
An empty tail closes the run. The equations for intermediate lengths
are valid only on success. Fields retain their own identities through
the ordinary projection rules. An unrelated test uses the ordinary
conjunction rules, including their 32-step limit.

The verifier does this before refining both arithmetic operands. Under
strict evaluation, doing that work first repeatedly invokes elimination
on intermediate lengths. The runtime still tests just the projections
required by the pattern. Comparing the length of the entire input
against a literal there could scan a long list for a short pattern.

For a repeated match, `holds` and `fails` can use an existing length
constraint directly. This matters when the remaining field constraints
would take general elimination past its row limit. Without that lookup
the following probe still failed at 64 elements.

```sh
work=$(mktemp -d)
for n in 8 12 16 24 32 64 128 256 512; do
  fields=$(python3 -c 'import sys; print("x" + ",_" * (int(sys.argv[1])-1))' "$n")
  cat > "$work/Pick.tel" <<EOF
pick (PackFix [$fields]) = x
pick _ = emptyTree
law repeated i = pick i === pick i
step (_, (s,i)) = (s,i)
EOF
  time telomare check "$work/Pick.tel" --compiler "$compiler"
done
```

With ordinary conjunctions the original 32-step budget reached
length seven. Doubling it passed 8 and 12 but failed at 16, 24 and 32.
The length rule passed through 64 with the original limits.
Before incremental solving, in a local x86-64 run, 32 took 5.9 seconds
and checking 64 took 23.2 seconds. This still builds and checks the
individual projections. At 64, changing the claimed length to 63 or
65 in a separate comparison against `spine` failed, as did swapping
the first and last fields.

The local native compiler executable grew from 31,809,616 to
32,665,680 bytes. An experimental version called the arithmetic
fallback at two sites and grew to 34,619,472 bytes. Returning an
optional test first lets specialization share the fallback.

### Incremental difference constraints

Each new projection extends a path with facts about lengths. Repeating
elimination on the whole path made even feasible branches expensive.
Here are median wall times for the 64-element probe above, including
CLI startup, over three local runs per variant in alternating order.

| Branch feasibility check | Seconds |
| --- | ---: |
| General elimination | 20.81 |
| Try assigning every variable zero or every variable one first | 10.09 |
| Cache those two candidates across extensions | 10.15 |
| Maintain the least feasible assignment for difference constraints | 0.55 |

Caching saves a scan but loses both candidates as soon as a length
must exceed one. The graph can assign a different value to each tail.
In a separate run it checked 128, 256 and 512 elements in 0.62, 0.98
and 3.84 seconds respectively. At 512 the checker rejected lengths
511 and 513 and a swap of the first and last fields. These timings
measure verification of this law. The local compiler grew from
32,665,680 to 33,001,640 bytes.

`Linear.Constraints` keeps the original rows alongside a persistent
graph. A row `c + y - x >= 0` gives an edge from x to y with offset
−c. A fixed zero vertex covers missing operands. Initially every
natural variable is zero. On insertion, check the new edge and
propagate only strict increases along outgoing edges.

Every increase is necessary in every solution, by induction from the
old lower bounds. Once the queue empties all edges hold, so the bounds
themselves give the least solution. Raising fixed zero is impossible.
Raising the new edge's source is also impossible. Every strict increase
traces back to that edge, and subtraction clamped to zero can never
produce a strict increase. Returning to the source with a higher value
therefore witnesses a cycle with positive total offset.

To prove `r >= 0`, temporarily insert `-1 - r >= 0`. A conflict proves
the goal and a feasible assignment supplies a counterexample. Sibling
branches retain the original graph. If a row falls outside this form
or one insertion needs more than 512 work items, the checker falls
back to the existing conservative solver with the full row list.
Internal callers of `impliesRow`, `equivalent` and `refutedByCases`
can wrap a list with `extend unconstrained rows`. The raw `refuted`
entry point still runs elimination directly.

The fallback can still leave valid claims unproved. Insert 20 copies
of `z >= y`, then `y + i >= x` for i from 0 through 33, then `x >= 40`.
The newest outgoing edge runs first. Raising y from 7 through 40
revisits all 20 copies each time, exhausting the graph budget. General
projection also hits its limit when asked to prove `z >= 40`. Reversing
the input order proves the same claim.

An experiment kept just the strongest edge per destination in a
second map. It proved the redundant example in both orders. It added
61,480 bytes to the compiler and checked the 512-element probe in
3.34 and 3.39 seconds against 3.13 and 3.15 with adjacency lists in
the same session. Keep lists for now. Revisit merging if real laws
produce enough parallel edges to hit the limit.

`FrontCheck.checkDifferenceBounds` exercises reordered insertion,
sibling branches, positive and balanced cycles, and a contradiction
that needs both earlier bounds and a general row with coefficient two.

### Entry invariants

The structural mapping proof can inspect a recursive map with a result
contract on unrestricted parameters. It uses the clauses for identity
and composition. The independent header check must still prove the
postcondition.

In [Linear](../self-host/Linear.tel), `tighten` checks the divisor before
passing `divide n` to a traversal. Specialization turns the captured
`n` into an instance parameter. The local proof of that instance starts
with an arbitrary parameter, so it loses the caller's bound.

After a failed precondition, [Verify](../self-host/Verify.tel) tries
strict comparisons between parameters and constants or other parameters
as entry invariants. It checks each proposed inequality on every incoming
call, including back edges and calls inside proofs. Callers with these
obligations use the full symbolic walk. A failed retry preserves the
original diagnostic. This works for a divisor of any size. Enumerating
small spine lengths instead ran out of the 24,000-step budget on
`tighten` and could not distinguish two divisors above the cutoff.

## Native code

### A table instead of visits

Selecting fields of arguments and results used a worklist. A visit to a caller
moved a need through one pending call, asked for new variants and queued the
caller again. The work had to be bounded, so each caller had 128 visits plus
up to 128 for its size. New variants were charged to the same account.

The account caused trouble for as long as it existed. The
[log](../bench/native/EXPERIMENTS.md#local-demand-worklist) has one section
each for reusing variants, charging by size, accepting requests one by one,
making room for late requests and ranking them by the calls they eliminate.
Every fix moved the point where a program fell off the cliff. At `51a4742` a
chain of 240 calls took 767 debits and one of 245 took 115,362.

[Layouts](optimizer.md#goals-and-answers) asks a question once per routine
and layout instead of once per call. Its answer includes the argument
layouts, which lets one backward walk do what took a visit per call. Charges,
priorities, retries, links and conversions between two generations of
layouts all became unnecessary. The compiler is 150 lines shorter and the
correctness argument 120.

| | Worklist | Table |
| --- | ---: | ---: |
| Chain of 245 calls, debits | 115,362 | 782 |
| Chain of 1,000 calls, debits | not tried | 3,047 |
| Chain of 1,000 calls, seconds to compile | 0.24 | 0.10 |
| Compiler builds itself, million debits | 1,372 | 1,353 |
| Compiler, bytes of machine code | 15,610,537 | 15,202,219 |

Of 31 [small programs](../bench/model/programs.txt) 26 kept their code. The
other five take the same debits, fewer cells and up to 10% fewer instructions.
We also compared the outputs of 30,000 random programs on nested pairs under both
compilers and found no difference. In 5,000 of them the new compiler had
tiny limits, so that it often had to start over.

Two attempts were wrong in instructive ways.

* The first version converted each projection to the layout its uses needed.
  Debits and cells were as good as now, but the programs with a `Map` ran up to
  18% more instructions and took up to 30% more cycles. The meter does not see
  projections. Now a value keeps its layout until a call, a result or a decision
  has to agree on one.
* Before fusion, a variant of `map` that returns only the head looked like a
  gain. It kept fusion from computing the head inside the one arm that used it.

A review then found that the table still had cliffs, because it kept two
cutoffs from the worklist: 64 bindings per variant and 1,024 variants
per component.

| | Cutoffs | Limits per routine |
| --- | ---: | ---: |
| `stats` with `fst p+...+2`, 64 bindings, debits | 46 | 46 |
| The same with `+1+1` for `+2`, debits | 114,626 | 46 |
| `stats` before 1,024 other selections, debits | 6,190 | 6,190 |
| `stats` after them, debits | 120,770 | 6,190 |
| Code from 46 lines in which goals double at each level, bytes | 11,412,597 | 78,496 |

The last one was possible because a request checked the number of variants
before it settled the goals below it. We tried three replacements.

* *Charge each goal the size of its source.* This refused 200 selections from a
  record whose variants were tiny. The program with all variants was smaller
  than the one without.
* *Charge the new code to the component, and drop the dearest goals if it is too
  much.* This is independent of the order. But 600 cheap goals on one routine
  used up the account and a slightly dearer goal on `stats` was dropped for it.
* *Give each routine its own share, and compare it after a complete search.*
  Now other routines have no influence, except through the bound on
  the search. We kept this one.

The [remaining cliff](optimizer.md#limits) is a budget for code.

### Sharing expansions instead of decisions

The plan was to choose between the original routine and its variants by cost,
with a limit on the size of the program. First we checked how much there is to choose.
Taking every variant or none gives the same code for 78 of 79
programs, and the other one is both smaller and faster with its variant. In the
compiler all variants together add 0.6% code and save 0.05% of the debits. A
search would have nothing to decide.

The choice that matters for size is another one. The specializer made 72,259
expansions of nonrecursive definitions while building the compiler, and only
about 3,600 of them differ. The old sharing pass ran on the lowered plan. It compared
decisions with at most two inputs, and saved 6% of the code.
[Expansions](optimizer.md#sharing-expansions) compares whole
expansions after optimization.

| Compiler built by itself | Before | After |
| --- | ---: | ---: |
| Machine code, bytes | 15,202,219 | 7,718,915 |
| Time to compile the same sources | 11.7 s | 10.9 s |
| The same, million debits | 1,347 | 1,300 |
| Time to only check them | 3.87 s | 3.88 s |
| The same, million debits | 763 | 766 |

Checking runs the same work in both, so it shows that the code
itself is as fast as before. Without sharing, the new sources give more than 16 MB.

How much work should an expansion do before it becomes a call? An eighth of the work
on its cheapest path gives up almost no speed. The same number also serves as a setting for
[smaller code](optimizer.md#limiting-the-size), where the sizes are listed.

**Why not before optimization?** The first version shared right after the proofs. There
is less to optimize then, so the compiler compiled itself in 7.9 s. But a call also hides
code from the optimizer, and sometimes that keeps it from removing a loop. We
added one rule after another for code that has to stay in place. Two
reviews and the random programs found these gaps:

* Five folds in a shared definition were separated from the `map` that
  produced their input, which took 50% more debits.
* A function counts the nodes of a tree with a known size. Inline, that took
  1 debit. With `+1+1` instead of `+2` it was long enough to be shared, and the step took 40,019.
* The same happened again when the function called itself three times and one result was not used.
  Our rule looked for two calls.
* `f p = (if fst p then 1 else snd p)+...` doesn't need the second field if the first one
  is known to be true. Shared, the argument `fib 21` was computed anyway: 114,627 debits
  instead of 1. None of our rules were about such a fact.
* `fst (q+1,...)` with a long second part looked expensive enough for a call,
  although only the addition is left after simplification.
* Equal code was recognized by the distance between registers. An assertion in one of two
  definitions changed that, and so it decided whether they were shared.

A rule can only list what the passes do today. When sharing comes last there is nothing
to predict, and the module with the rules is gone. The examples above now
cost 1 to 3 debits. The price is that the optimizer sees every copy, which takes
3 s when the compiler builds itself.

**Calls also matter to the scheduler.** This one was not in any review. The scheduler made
pairs of neighboring calls. Two recursive calls
with some arithmetic between them ran in parallel. When the arithmetic
became a call, one of them was paired with that instead, and the longest path
went from 23 to 4,095 debits. Ignoring calls without a loop fixed this example. But with three
recursive calls, a pair leaves one out. A decision between them happened to keep the
right two together, and sharing it took the path from 179 to 20,479. Now the scheduler makes
[groups](native-backend.md#scheduling-independent-calls) of any size, and the path
is 27 without sharing and 40 with it. This was a weakness without sharing as well: a loop between two
recursive calls had a path of 8,703 and now has 133. The compiler itself takes 6.9 s with four workers,
instead of 7.4 s with pairs and 7.9 s before sharing.

**Forecasts were too low in two cases.** `native-time` got a version of every routine without
recursion that only computes its debits. It assumed that the sizes of the state and
the input are in the frame, which is only true in the entry block. And we
had removed a check for calls that appear late, because we thought that only the
old sharing pass made them. But `same` also became a call during lowering.
Now it does so before anybody counts calls, and the frame's layout is
an argument.

Our tests missed most of this, because the random programs had no trees and we
only compared their results and forecasts. [A script](../test/compiler/sharing.py) now
compiles each program with and without sharing. In 1,000 programs the results and cells agreed, and all
forecasts gave the exact debits, except for one program that is too large for the span forecast. In another 400
sharing added 0.03% to the debits and made the longest paths 2.2% shorter. None took 1.3 times the
debits and at least 200 more. The longest path of a few grew by more than that, up to 1.76 times.
We also ran the script on a compiler that shares everything it can, without looking at the cost.

#### A smaller step can be faster

At first we claimed that `--max-size` gives up as little speed as it has to, because `p` bounds what
the calls cost. A review found a counterexample. A function chooses between four long sums and a short one,
and it is used twice.

| Limit, bytes | Step, bytes | `p` | Shared | Instructions, sums | Instructions, short path |
| ---: | ---: | ---: | --- | ---: | ---: |
| 8,540 | 8,540 | 8 | each sum | 787 | 181 |
| 8,539 | 7,335 | 4 | the whole function | 715 | 205 |

With `p = 8` the cheap path rules out sharing the whole function, so each sum becomes a call. With `p = 4` one call
replaces them all. Neither step is faster for every input, so a bound per region can't put the
steps in order. We kept the order as a preference and dropped the claim.

The same review found that dead code took part in sharing. A recursion that nobody called anymore
contained a sum that the step also used. Sharing it made the step larger, 1,904 bytes instead of 1,853, and
then the recursion was thrown away. Now the optimizer removes such routines before anything is shared, and
later passes don't have to ask which code will count.

Three tests of `native-cost` then failed. It has a predictor that only computes what the step needs, and it
used the general one for a step without any solved recursion. In these tests the only such recursion was
a dead one. The exception had no benefit, so we removed it. In 91 programs the bounds are the same and the
forecasts are 9% smaller.

The third finding was about compile time. Each call that joined a group walked through all the others. These
are million debits for optimizing and scheduling a block with that many independent calls.

| Calls | Pairs | Groups, first version | Groups |
| ---: | ---: | ---: | ---: |
| 512 | 8.1 | 10.6 | 8.2 |
| 1,024 | 11.5 | 20.9 | 11.4 |
| 2,048 | 21.4 | 58.1 | 20.4 |

Emitting the code of 1,024 calls costs more than that, 109 instead of 93 million. All results are
alive at once there, and the emitter walks over the live slots at each decision and call. Each join is a
decision, and a group has twice as many as pairs. We left that alone, because it takes hundreds of
live values in one block to notice.

### Frames and registers

The following measurements compare the self-hosted compiler sources
at `6f9d830` and the direct lowering, both built with the new compiler.
The executables ran on a Ryzen 9 9950X with the same runtime and 65,536
arena cells. Each run started a fresh process at state zero and passed
the repeated input through pipes, checking every output. Times include
startup, parsing and formatting. After one warmup per executable, the
order alternated for seven paired runs. The table gives median elapsed
times for those streams. Other tests ran concurrently.

| Example | Record | Records | Previous | Direct |
| --- | --- | ---: | ---: | ---: |
| SumList | List of 1,000 ones | 2,000 | 223 ms | 163 ms |
| Length | List of 1,000 ones | 1,500 | 380 ms | 296 ms |
| Gcd | `(10946,6765)` | 80,000 | 223 ms | 151 ms |

A second experiment used the same streams and machine. It compared the
initial direct backend, fixed slots alone and the combination of fixed
slots, parallel register moves and projection forwarding. These are
medians of nine runs after one warmup, rotating the order of the three
executables. Compare columns within this run since other tests were
running during both experiments.

| Example | Initial direct | Fixed slots alone | Fixed slots, register moves and forwarding |
| --- | ---: | ---: | ---: |
| SumList | 174.8 ms | 75.4 ms | 74.6 ms |
| Length | 299.0 ms | 295.5 ms | 298.4 ms |
| Gcd | 165.9 ms | 78.2 ms | 72.3 ms |

Most of the improvement came from eliminating the argument list at
each tail call. An earlier experiment cached two slots in R14 and R15
across calls. It still had to maintain frame copies for collection,
and all three medians were within 2% of slots alone. We dropped that
version. Length saves a continuation on every call and saw little change.
The [dispatch measurements](../proofs/native-recursion.md#where-termination-comes-from)
show why the instruction meter alone is a poor predictor of elapsed time.
The [native benchmark suite](../bench/native/README.md) compares the
current backend with hand-written C using the same staged inputs. It
measures dispatch and full text records separately.

To isolate the remaining cost, we compared `5e8517c`, saving only live
registers in its existing environment representation, and giving every
label fixed slots with the compact continuation stack. The same three
streams ran in rotating order for nine measured runs after a warmup.
Other tests ran concurrently. Times are medians. Fresh cells count
allocations during one dispatch from state zero without collection.

| Example | Previous | Live captures alone | Fixed slots and compact stack | Fresh cells in the three versions |
| --- | ---: | ---: | ---: | ---: |
| Length | 295.2 ms | 254.4 ms | 99.7 ms | 11,003 / 9,002 / 1 |
| SumList | 75.0 ms | 75.1 ms | 74.6 ms | 1 / 1 / 1 |
| Gcd | 70.1 ms | 71.5 ms | 71.9 ms | 21 / 21 / 21 |

The simpler change still rebuilt the machine state on every call and
return. On `Length` the final change eliminated those allocations while
all three versions charged 2,003 instruction debits. The split recursion
fixture `spread 100` needs captured fields. It went from 2,579 to 2,183
to 596 fresh cells. Its meter fell from 1,191 to 399 debits when the
shorter captures eliminated long environment reads.

### Live slots

In the [two-list regression](../test/compiler/BuildCheck.hs), only the head of
the first list is needed while building the second. At input 64, tracing
every slot below the current depth required 131 arena cells. Tracing the
live slots let the same program finish in 65 cells. The forecast still
covers all fresh allocations without relying on collection.

When both versions had enough space, their elapsed times were within
1% of each other. For 2,000 records of input 1,000, the medians were
71.1 ms and 70.7 ms at 2,050 cells, and 70.4 ms and 70.7 ms at 65,536
cells. Each pair ran in alternating order for nine measured runs after
a warmup. Times include process startup and I/O.

Giving each call a live bitmap alone increased the compiler's root
tables from 23.8 MB to 27.4 MB in an initial experiment. A single local
at a high index made every bitmap in its function wide. Reusing slots
addressed this problem. The following comparison uses identical BuildMain
sources for both builds. Bitmap bytes count the rows used by the runtime,
excluding alignment and placeholders for empty tables.

| BuildMain | Prefix maps | Live maps and slot reuse |
| --- | ---: | ---: |
| Entry frame slots | 11,962 | 38 |
| Sum of frame slots | 71,722 | 8,586 |
| Bitmap bytes | 23,727,891 | 76,868 |
| Instruction bytes | 22,512,376 | 22,512,376 |
| Executable bytes | 46,402,552 | 22,752,248 |

The analysis costs compiler time. Single local builds of these sources
took 30.8 s with the previous emitter and 46.9 s with the new one,
including the CLI and linker. Concurrent work varied between runs.

### A pattern that did not compile

The plan uses a separate `DivPart` constructor because the runtime's
quotient and remainder opcodes 6 and 7 already name portable library
functions in `Use`. Keeping the projection check in its own function
also matters for self-hosting. Matching the layout, operation and whole
suffix in one nested pattern inside the recursive translator failed to
finish a self-build in four minutes. With the smaller match the same
compiler built the next stage in about 40 seconds.

### Replacing the C calling convention

Generated routines used to follow the C calling convention. Every call went
through `nl_x86_call`, every routine saved registers and tested the status
of each call, every helper wrote its result to memory and every argument
list was a chain of heap cells. The profile of the compiler compiling itself
was flat. The cost was in the volume of instructions, which missed the
instruction cache, and not in any one helper.

These are successive versions of the code generator, all compiling the same
sources of BuildMain. The [benchmark notes](../bench/native/EXPERIMENTS.md#a-register-convention)
give the method and the final comparison.

| Change | Self-build, one worker (s) |
| --- | ---: |
| Baseline | 26.8 |
| Four passes, rare code apart, dead writes dropped | 20.0 |
| Arguments evaluated into the callee's slots | 18.1 |
| Direct calls and fixed registers | 16.0 |
| One tag test per pair, comparisons left in the flags | 15.3 |
| Small numerals and bits need no tag test | 15.3 |
| Huge pages for the two halves of a large arena | 13.3 |

The sixth step removed 6% of the instructions but no time. We kept it because
it takes few lines and makes the code smaller. The last one is in the
runtime. It asks for huge pages when a field array takes at least 64 MB, as
the collector and the program both follow pointers across all of it.

We also tried the following and dropped them.

* **Interleaving the two fields of a cell.** This cut data cache misses by
  13% but the self-build took 4% longer. Walks along the second fields are
  common, and they lost their dense stream of memory.
* **A smaller arena.** Collections cost more than the better locality
  gained, at every size we tried.
* **Huge pages for the collector's own arrays.** They gained 1.5% and took 18%
  more memory.
* **A global register allocator.** We did not build one. The processor we measured
  usually forwards stores to frame slots for free, and 47% of its lost
  slots wait for memory outside the frame. The collector would also need
  registers spilled at every call.
* **A bound on the depth of shared helpers.** The sharing pass used to discard
  its work if a chain of calls got too close to the runtime's limit of 512.
  A call now takes 32 bytes of native stack, so the rule is gone.
* **Returning several values without a cell.** See below.

A routine whose every path builds a pair could return the two fields and leave
the cell to callers that need one. We expected this to be the next large gain,
and measured the ceiling before building it. An analysis found the pairs that
both the routine always builds and the caller only takes apart. The compiler
then allocated one *extra* dead cell for each of them, which costs about what
the optimization would save. Repeating the extra cells makes the cost visible
above the noise. These are self-builds with one worker, in billions of cycles.

| Extra cells for each avoidable cell | Cells (millions) | Cycles |
| ---: | ---: | ---: |
| 0 | 1514 | 56.8 |
| 1 | 1598 | 57.0 |
| 4 | 1852 | 61.4 |
| 8 | 2191 | 66.8 |

The avoidable cells are 5.6% of all cells and cost about 2% of the time, going
by the larger doses. A single dose added only 0.3%, with slightly fewer
instructions than none. We did not find out why.
Most pairs that a routine returns are data that somebody keeps. A dead cell is
also cheap here, about 15 cycles with its share of the collections. The best
case we could write is a recursion that takes apart and rebuilds a pair at each
of 300 levels. It spends about a third of its time on those cells.

The change would give the plan, the emitter, the sharing pass, all the native
forecasts and the results of forked calls a second kind of return. That is
too much for 2%, so we dropped it. A program dominated by such a recursion
would be a reason to look again.

As a comparison, we edited only `lib/Map.tel`, whose nodes make up about 37% of
the cells. A tree balanced by size needs no height field, and the self-build
took 2% less time. It allocates as many cells as before, since the smaller
nodes sit in deeper trees. Keeping the height and dropping the size saved 6.6%
of the cells but took 8% longer, because `mapSize` had to walk the tree.
Counting cells is a poor guide to time.

Two lessons concern the language. The plan first held the arguments of
`Enter` as `List Code`. The Haskell checker accepted recursion through a
nested list only if the fold was written in place, so the constructor holds a spine
of `Fan` instead. And NativeTime's walk over the plan ended in a wildcard
that treated unknown forms as reading nothing. When `Enter` arrived, the walk
dropped the argument of a solved Fibonacci call and the forecast was 3 for
every input. The walk now lists its leaves, and anything else is an error.

### One call site for the verifier and emitter

The shape of this fallback matters to the compiler itself. Two explicit
branches that each called the verifier and emitter grew the compiler's
native code from 29,590,464 to 37,790,386 bytes in a local build.
Iterating over the candidates with one recursive function and emitting
once produced 29,580,840 bytes. The compiler inlines nonrecursive
helpers, so giving a repeated expression a local name can still leave
two copies of its code.
