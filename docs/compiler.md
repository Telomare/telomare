# Compiler internals, testing and limits

[newlang](../README.md) · [Running and hosting](execution.md) · [Resource bounds](optimization.md) · [Tests and reuse](store.md)

Use [the counter](../README.md#run-a-counter) to inspect the stages of a build.
Run these commands from the repository root with `newlang` on your path.

```sh
newlang types examples/counter.surface
newlang ir examples/counter.surface
out=$(mktemp -d)
newlang build examples/counter.surface --model digits -o "$out"
```

The first command shows the public interface. The second shows what
remains after specialization and proof. The last writes two Core terms
to the same directory. The compiler derives `counter.cost.core` from the
optimized step in `counter.core`. A rewrite can change the resources
needed to run a step even when it preserves the step's result.

## From source to Core

### Checking a program

This program accepts a list of raw trees, keeps the
numerals and returns their sum. A raw input always has a finite right
spine, so `forest` can give us all the elements. `decodeNat` returns
`Nothing` for a malformed numeral.

```haskell
total xs = sum (mapMaybe decodeNat xs)
law emptyTotal = total [] == 0
law singletonTotal n = total [natTree n] == n

step (_, (s,i)) = (s, total (forest i))
```

The two laws are proof obligations. The host runs only the step.
See the [language guide](../surface-language.md) for how signatures,
patterns and recursion affect checking. The [prelude](../prelude.md)
distinguishes a proved law from an executable property.

### Matching lambda parameters

The [type checker](../src/Surface/Typed/Check.hs) checks the whole row
of lambda patterns with the same coverage test used for named functions.
It records the result before erasing constructors. A tuple pattern is
exhaustive on a product. A cons pattern can miss the empty list, even
though both patterns become `PPair` in the erased tree.

The [specializer](../src/Surface/Elab.hs) matches the fields in both
cases. If the row is exhaustive, a failed match represents an impossible
encoding and produces no proof obligation. Otherwise the prover must
still rule out failure. The same rule applies when more arguments await
the result of the lambda. Only successful matches receive those arguments.
The [bootstrap resolver](self-hosting.md#what-did-lambda-patterns-expose)
exposed this distinction when passing tuple patterns to `foldr`.

### Applying a match result

An exhaustive `case` or named function may still need a fallback for
encodings outside its input type. The type checker marks that fallback
with `EUnreachable`. In `(case p of (x,_) -> extendTree x) y`, only the
real arm receives `y`. Applying an ordinary zero there would fail
during specialization whenever the compiler could not see the pair.

For a data result, the specializer emits zero on the impossible path.
For a function result, an impossible path leaves just one static
function. The specializer retains its projections and checks, so a
later call can use the captured fields. For a [partial lambda pattern](self-hosting.md#saving-the-result-of-a-guarded-lambda)
or a [partial helper](self-hosting.md#saving-a-function-returned-by-an-empty-list-helper),
the unmatched path emits a failure and supplies no result. The prover
must rule it out at the original application, even if the function is
never used. Further arguments cannot be applied on a failed path.
The [bootstrap example](self-hosting.md#applying-the-result-of-a-match)
exercises a helper with one argument left to supply.

When an `if`, a `case` or a [helper's clauses](self-hosting.md#passing-the-result-of-a-multi-clause-helper)
select between functions at runtime, the
specializer keeps the statements from both arms under the original
test. This checks match coverage, assertions and calls at the point
where the function is bound, even if it is never applied. The branch
returns a dummy zero on either path and disappears after verification.
If the result is still a function, the specializer saves the tested
value and any arguments already supplied. For a clause match it saves
the definition and the evaluated arguments, including any supplied
beyond the definition's arity. Each subsequent application
adds its arguments after the saved ones. Recursive callbacks carry
these arguments through the same specialization machinery as other
partial applications. See the [eager match](self-hosting.md#eager-matches-that-return-functions)
and [partial application](self-hosting.md#partially-applying-a-conditional) examples.

### Matching numeric literals

[Type checking](../src/Surface/Typed/Environment.hs) marks a literal
pattern as `PCheckedNat` after unification with `Nat`. This includes the
code points in a string pattern. [Elaboration](../src/Surface/Elab.hs)
can then compare the scrutinee with a literal in one test. Zero uses the
existing zero test. Positive literals use the same equality operation as
`==`. A known numeral selects matching rows at compile time.

On a hit, remove that test from all rows with the same literal and
discard rows with other literals in that column. On a miss, discard only
the rows with that literal. Keep variables and wildcards in both branches
in their original order. The rest of a row can still fail.

This works only for columns whose refutable patterns are all checked
numeric literals. Core equality compares right-spine lengths, so it would
accept the raw tree `(1,1)` as the numeral `2`. Tree patterns and constructor
encodings still use structural tests. See the
[lexer measurements](../self-host/README.md#numeric-patterns).

### Sharing the remaining clauses

A variable or wildcard survives both sides of a structural test. When
successive clauses inspect different fields, compiling the remaining
clauses at every failure can multiply the size of the decision tree.
[`matchRows`](../src/Surface/Elab.hs) can instead test the first row
as a Boolean and compile the remaining rows once on failure. On success
it matches only the paths to bound variables. These pair tests let
structural descent see the parents of each recursive argument.

The extra branch is reserved for dynamic matches that test both fields
of a pair and look further inside one of them. A later row must accept
the whole column, and each later pattern in that column must have a
way to miss the first. Otherwise the ordinary matcher can discard
shadowed clauses or specialize known fields. Simple list prefixes
retain their direct tests. See the [comparison](../experiments/constructor-matches/README.md).

An explicit clause of just variables and wildcards makes the implicit
coverage condition trivial. The impossible fallback added by the type
checker is different. The prover can use the shape facts from the
original exhaustive match. Coverage tests discard all binders so they
never need to repeat the paths to bound variables.

### Proof obligations

The interface checker specializes each explicit promise with arbitrary
admissible inputs. It follows linked references, including those inside
contracts. It also checks the strict initializers of each module.
Verification leaves the definitions unchanged. Requirements in an
unannotated helper stay on their expressions, where a caller's branch
facts may discharge them. Each specialization must establish termination,
including any inferred measure.

Contracts, annotations, match coverage and measure decrease all
become "this value is nonzero" obligations in the intermediate form. The
prover runs each body symbolically, forking on tests of unknown values,
unfolding calls with known constructors or fully concrete inputs within
the proof budget, and checking arithmetic by [integer elimination](../proofs/linear-arithmetic.md).
Each branch remembers abstract primitive results so repeated tests can
use earlier facts. A [folded call](../proofs/obligations.md#resuming-folded-calls)
can resume when a binding refines its arguments. Other bindings leave
it alone. When proving `step` or checking a recursive function
on its own, the compiler works backwards from obligations to determine
which values need their whole tree, only a spine length or no computation.
The `step` proof can also bound a choice between two numeral literals by
their interval. Recursive function checks keep exact branches and can
skip calls whose results and caller facts are unnecessary.

When no callee needs caller facts, a [direct proof](../proofs/obligations.md#direct-proof-of-a-slice)
first tries the reduced block with explicit contracts and ordinary
symbolic evaluation. If it fails, runs out of statements or misses
a linear measure bound, the prover tries the same block with inferred
shape and length facts and induction. This keeps useful interval bounds
available during the retry. The last attempt restores the original
bindings and exact splits.

Before starting a proof, the prover looks for remaining checks
in the body, including calls that need facts from their caller.
A postcondition such as the length guarantee on `append` supplies a
fact at the call site. The prover checks for obligations inside that
predicate too. If no checks remain, it skips symbolic execution of the
body. It repeats the scan when a callee starts requiring caller facts.
The same rule applies to the synthetic entry for an explicit signature.
A symbolic input is retained only if a remaining check or computation
uses it.
These optimizations leave the emitted program intact.
See the [completeness checks](../experiments/Completeness.md)
for examples and remaining gaps. Projection can generate many constraints
and large coefficients can require many cases. When a
function with no contract of its own (say `map`) has obligations that depend
on its caller, it is verified at each call against the facts known there.
The prover processes callees first and retries a mutually recursive group
when another member needs caller facts. This lets a guard justify an
assertion through several [recursive helpers](../experiments/caller-facts/README.md).
Explicit contracts still require independent proof.

The [size inputs](../proofs/obligations.md#boundary-sizes) to `step`
count every pair in the state and input trees. The prover tracks a
count when the proof reads it. For example, if the state count is
positive, `head (forest s)` is safe. A count of two still allows just
one element whose own count is one. Matching the pair gives the
equation `count = 1 + leftCount + rightCount`. A numeral's count
equals its spine length. Stream invariant checks use these same rules.

[Surface.Transition](../src/Surface/Transition.hs) identifies parameters
forwarded unchanged on every recursive edge, including calls inside
proofs. They form a fixed environment. For example, in the branch
`a < b`, a callback in `map` can rely on that comparison throughout
the traversal if it captures both values. The same rule preserves a
[captured singleton](self-hosting.md#matching-a-captured-singleton)
even if the initial accumulator happens to be the very same list.

For changing state, induction tracks spine bounds, linear relationships
between arguments and the shape of folded results such as
[`map forest xs`](self-hosting.md#capturing-a-list-tested-through-map).
For example, if a loop tests `x < y`, the prover can try `y - x >= 1`
over the integers. The caller must establish it. An update to
`(x+1,y+1)` preserves the difference. An update to `(x+1,y)` can
make the arguments equal.

Every edge back to the entry must re-establish the proposed facts.
The prover drops each fact that fails and retries. If the initial
visit needs its own guard, the prover can check it separately and prove
safety from the calls it makes ([rule 6](../proofs/obligations.md#rule-6), §9.5).

When a folded result is zero, the prover uses
[shape summaries](../proofs/obligations.md#zero-results-of-folded-calls)
to infer which arguments must also be zero. For example, an empty result
of the loop behind [`reverse`](self-hosting.md#testing-a-reversed-list-for-emptiness)
requires an empty input and initial accumulator. The same reasoning
works if each update replaces the accumulator with a singleton.
[Surface.Shape](../src/Surface/Shape.hs) derives these implications from
Boolean conditions on the specialized computation. It checks each
argument independently and replays the proposed implications before
the prover uses them. For example, an empty result of `zip xs ys`
alone cannot establish which list is empty.

The prover also looks for an [exact result length](../proofs/obligations.md#affine-spine-lengths).
For example, the result of `map (\_ -> i) xs` has the length of `xs`
regardless of the size of `i`. A fold that prepends two cells per step
returns the initial accumulator length plus twice the input length.
Short executions suggest coefficients. Induction on arbitrary trees
must prove the equation before a caller can use it. An
[always empty result](../proofs/obligations.md#an-unconditionally-empty-result)
has the constant equation zero. Even without an exact equation the prover
can check whether an [empty argument guarantees an empty result](../proofs/obligations.md#preserving-an-empty-argument).

For [mutually recursive functions](../proofs/obligations.md#mutually-recursive-results)
the prover checks the proposed equations together. If one fails, the
other functions must justify their equations again without it. Functions
with no exact equation can still establish different bounds. For example,
two functions that alternate emitting zero and two cells per visit
can establish that the first returns at most the input length and the
second returns at most one more.

The prover can also [bound an input from a folded result](../proofs/obligations.md#bounding-an-argument-from-the-result).
For example, if `takeWhile p xs` has two cells, `xs` has at least two.
If `all p xs` fails, `xs` has at least one. A callback can keep the
bound on `xs` even when it has no access to `p`.

The compiler erases obligations after proving them.
The [obligation soundness argument](../proofs/obligations.md)
explains the six rules and their assumptions. Run
`cabal exec --offline -- runghc -package=newlang -iexperiments experiments/ObligationChecks.hs` to test
generated obligations against the direct interpreter.

Rule 6 can also use an arithmetic annotation as the induction hypothesis.
For example, the following step proves that mapping preserves list length
without an explicit contract on `map`.

```haskell
step (_, (s, i)) =
  let xs = forest i
  in (s, assert (\r -> length r == length xs) (map (\x -> extendTree x (natTree 1)) xs))
```

### Structural descent as dataflow

[Surface.Descent](../src/Surface/Descent.hs) derives call argument origins
from the first-order IR of each specialized instance. A forward pass
starts with one root per parameter and follows aliases and projections.
It checks for strict descent at the call, so a projection can precede
its guard.

```haskell
f xs = let ys = tailOrEmpty xs in if nonempty xs then 1 + f ys else 0
```

Here `ys` is always the second projection of `xs`. Only the true arm
establishes that `xs` has children. The false arm of `null xs` would
work too. The first pass checks direct matches without changing their
control flow. For groups that still lack a bound, the analysis also
propagates facts through [computed guards](self-hosting.md#boolean-guards-on-list-traversals).

```haskell
f xs = let one = if nonempty xs then null (tailOrEmpty xs) else False
       in if one then 1 + f (tailOrEmpty xs) else 0
```

The analysis computes separate facts for a value's nonzero and zero outcomes.
At a conditional, the analysis keeps what all feasible ways of reaching
each outcome have in common. Here `one` can be true only for a singleton,
so the recursive call is safe. Its false outcome covers both empty and
longer lists. Replacing `one` with `nonempty xs` would change the answer.
The compiler simplifies a guard to a test of a projection only when
the two outcomes establish opposite facts about that projection.

### Guards computed by recursive helpers

```haskell
count xs = if any isPair xs then 1 + count (tailOrEmpty xs) else 0
```

The empty clause of `any` returns `False`. A true result therefore
proves that `xs` is nonempty, even if the analysis knows nothing about
the predicate or the recursive result inside `any`. A false result
gives no such guarantee. The code still tests `any isPair xs` because
a nonempty list can consist entirely of leaves.

If local analysis leaves a group without a bound, the compiler visits
the call graph in dependency order. The [abstract value operations](../src/Surface/Descent/Domain.hs)
summarize each helper by the shapes of its parameter paths implied by
each result outcome. A caller interprets those paths on its actual
arguments. For example, `any isPair (tailOrEmpty xs)` returning true
establishes that both `xs` and its tail are nonempty.

The same analysis infers that a false `all p xs`, a nonempty
`filter p xs`, and a positive `length xs` require a nonempty input.
The guards `length xs >= 1` and `length xs > 0` both reduce to a list
test. A stronger guard such as `length xs >= 2` permits descent on the
true branch but must still distinguish a singleton from a longer list.
A [computed bound](self-hosting.md#descent-under-a-positive-computed-bound)
such as `length xs >= n + 1` also guarantees a cell. The comparison
still runs with its original threshold.
The analysis uses the specialized bodies, so user-defined helpers work too.
Every member of a recursive group must obtain a bound before the
group can supply summaries to its callers. The guard analysis treats
calls within the group as unknown.

### Recursing on a returned suffix

```haskell
f n xs = if nonempty xs then 1 + f n (drop n (tailOrEmpty xs)) else 0
```

The first step into the tail is strict. The call to `drop` can only
move further along that tail or leave it unchanged. This justifies
right-spine fuel for `f`, even when `n` is zero.

The same rule applies to a recursive argument computed locally.
For `if length xs > 1 then f (tail (tail xs)) else xs`, the first
tail is strict and the second returns a suffix of it. The prover
still checks that each `tail` has a nonempty input. With two total
`tailOrEmpty` calls, `nonempty xs` alone suffices.

For a bounded group, the compiler checks which parameters always
contain the returned value on their right spine. It tries these claims
together for mutually recursive helpers and discards any that their
bodies fail to establish. It also records what must hold for a helper
to return a nonempty input unchanged. For `drop n xs` that requires
`n == 0`. A caller that knows `xs` is nonempty can therefore recurse
on `drop 1 xs`, or on `drop n xs` after testing `n > 0`. Without the
test the latter call may repeat forever.

The analysis recognizes a matched pair rebuilt from its original
fields, as in `dropWhile`. A helper such as `filter` can retain the
first element and remove later ones, so its result need not be a
suffix. A length bound alone cannot justify this structural rule.

### Recursive descent parsers

The [prefix parser](../examples/surface/PrefixTree.surface) reads two
subtrees after a zero token.

```haskell
tree (0:xs) = bindParse tree (\a -> mapParse (PairOf a) tree) xs
tree (x:xs) = Parsed (Leaf x) xs
tree [] = Rejected 0
```

[Surface.Descent.Returns](../src/Surface/Descent/Returns.hs) tracks
suffixes in fields of constructed results. For `Parsed a rest`, the
constructor tests establish that `rest` is a suffix of the input.
The error payload of `Rejected` has no such requirement. The analysis
derives the relationship from the specialized bodies and works with
user-defined result types too.

The first call is safe because the parser has already consumed the
zero. By induction its successful result leaves a suffix of `xs`.
That suffices for the second call to descend from the original input.
The checker uses only earlier calls and tests available at each call
site. Left recursion that passes the original input straight back to
the same parser still fails.

After proof erasure, fuel planning checks whether each child starts on
the preceding child's remainder or a suffix of it. The returned remainder
must account for the last child too. This lets the compiler charge each
invocation with children to a distinct token and reserve at most
`2*n + 1` calls for this grammar. Continuation dispatch adds a fixed
multiplier. Replaying an earlier input can still terminate, but may
need exponential fuel. The linear bound covers calls into the recursive
group. Other work, including calls to separate helpers, has its own cost.

This analysis has finite search limits. Large branching bodies or deep
result layouts may still need an explicit contract. An inconclusive
consumption check retains the ordinary fuel plan.

### Choosing among children

A recursive argument can have several possible paths. Each must lead
strictly inside the same parameter of the caller.

```haskell
size (PackFix []) = 0
size (PackFix (l:r)) = 1 + size (if isPair l then l else PackFix r)
```

The recursive call takes either the left or the right child. Both paths
are strict because the outer match established a pair. If an arm takes
a deeper path, it can justify the extra edge with a test inside that
arm. An unknown value, an unguarded edge, the parameter itself, or
children of different parameters prevent a structural proof for that
argument. Calls inside proofs use the surrounding facts, and proof
assumptions stay local.

[Surface.Termination](../src/Surface/Termination.hs) checks for a
consistent decreasing parameter across every call in the recursive
group. The compiler can use right-spine fuel only when **every** path
goes exclusively right. For the example above it uses a bound on the
whole tree. The overlap check takes the pointwise maximum of the
possible subtrees for one call and adds the contributions of separate
calls. A second visit to `l` could overlap the first call, so it would
require the conservative exponential bound.

In the Haskell IR, `RCall` carries `[Maybe CallOrigin]`. An `Origin`
denotes one exact projection. A path in a `CallOrigin` identifies a
strict subtree containing the argument on its right spine, possibly
at the root of that subtree. The overlap check reserves the whole
subtree. Only exact projections can be substituted into code.
After proving each path's parent is a pair, use `callOrigin` to combine
them into evidence for one argument. It rejects an empty list, an
empty path or mixed parameters, and removes duplicates.

### Following fields through a view

The analysis can follow a child through a constructed value, including
one bound to a name and used more than once.

```haskell
data View = Done | More (Fix List)
view (PackFix []) = Done
view (PackFix (_:r)) = More (PackFix r)

size t =
  let v = view t
  in case v of
    Done -> 0
    More x -> 1 + size x
```

The two results of `view` carry different facts about `t`. Matching
`More` establishes both that `t` has children and that `x` is its
right child. The tag and payload refer to the same choice even when
the IR extracts the payload before testing the tag.

The wrapper itself has no input path. If the same tag can carry either
child, the analysis keeps both paths for the call. Replacing a value
with an existing projection still requires agreement on one exact
path. A join or projection with more than 32
alternatives falls back to facts true across all of them. See the
[argument for field tracking](../proofs/termination-and-fuel.md#following-constructed-fields).

### Specializing matches and callbacks

The elaborator can also try
[moving an immediate match into its producer](../experiments/match-specialization/README.md).
This can separate two child paths into distinct call sites. It can
also eliminate the temporary view, so groups that needed the full
analysis remain eligible for this optimization even after all calls
have a bound.

For groups that still lack a bound, including proof-only calls, the
elaborator can [unfold a recursive helper](../experiments/recursive-callbacks/README.md)
at the call site. This lets a callback use a child of the caller's
argument directly. The compiler checks each candidate for guarded
descent again before accepting it.

The helper must take a function argument and have no contract or
termination measure. Its first pattern test must inspect a known right
spine of at most eight pairs. The heads may be dynamic. The final retry
allows 32 expansions including base cases and 1,024 IR statements emitted
during expansion, shared across the entire elaboration. It uses the
ordinary clause matcher and preserves checks in the arguments and body.
If neither retry produces a program that passes termination checking,
verification sees the original program. All ordinary proof and fuel
checks apply to the selected program.

### Lowering recursion

The Haskell [lowering API](../src/Surface/Lower.hs) accepts the first-order
`Program` produced by specialization. To run the stages without a store,
use the following function with `Surface.Lower` and `Surface.IR` imported.

```haskell
compileEntry :: Program -> Either String LoweredProgram
compileEntry program = do
  checked <- verifyProgram program
  fueled <- planFuel (eraseVerified checked)
  lower fueled
```

* `VerifiedProgram` keeps the original IR and the proof of which instances
  qualify for linear measured fuel together. A proof cache hit goes through
  the same interface. Checking a synthetic signature host produces no
  executable program.
* `ErasedProgram` retains the verified source alongside the IR after removal
  of obligations and dead bindings. The prover also uses raw erasure for
  analysis. That operation alone cannot produce a lowering input.
* `FueledProgram` contains the reachable recursive groups and their size
  bounds. Erasure can split a group, so the compiler checks termination
  before erasure and classifies the runtime groups again afterwards.
* `LoweredProgram` keeps the emitted step, warnings, traversal bodies and
  optional recurrence plan together. Use `loweredStep` to get the Core term.

These types have private constructors. The old `lower linear program`,
`lowerWithFunctions` and `lowerWithBody` entry points are replaced by this
pipeline. The standalone `checkTermination` now takes just a program.
For ordinary builds, import accessors directly, for example
`import Surface.Compile (Compiled, compileFile, cStep, cIR, cErased)`.
`Compiled` is read-only. To run a modified Core term, pass it to
`Backend.Arena.prepare` so the arena uses only information from that term.

The seven Core forms are `id`, `zero`, `fst`, `snd`, pairing, composition
and `iter(f)`. On `(fuel, state)`, the iterator applies `f` to the state
once per right-spine node of fuel. For example, `iter(<zero,id>)`
maps `(3,5)` to `8`. The body needs no continuation flag.

Branches and early exit are [derived forms](../src/Core/Term.hs). The compiler
recognizes their canonical expansions and uses the same short-circuit
instructions for evaluation and prediction (spec §6.0). A stopped state
is a fixed point, so further iterations can be skipped. Core files use
unary `iter`. Rebuild cost artifacts together with programs.

Each group of mutually recursive functions becomes one `repeat`
running a small machine, one transition per iteration. If every recursive
call is a tail call there is no stack. Otherwise frames hold the live
variables of each continuation. With N a bound on the number of calls and c
transitions per call, the fuel is c·N, including the base case.

| Accepted by | N |
| --- | --- |
| 11.2, single call along the right spine | length of the argument + 1 (the argument with one extra spine node is the fuel when all calls are tail calls) |
| 11.2, other single or disjoint calls | 2·bound + 1, where the bound on the argument's node count is threaded from the boundary sizes (11.7) |
| 11.3, one call per path | m + 1 |
| 11.3a, proven automatically | 2·B·m + 1 |
| 11.2 overlapping calls, or 11.3b | B^(m+1), with a warning |

The [termination and fuel argument](../proofs/termination-and-fuel.md) derives
these bounds and accounts for the transitions used by continuation frames.

### Eliminating local bindings

Before emitting point-free Core, [`optE`](../src/Core/Build.hs) summarizes
free variable uses in each optimized subtree. It drops unused definitions
and inlines single uses. Only variables, zero and direct projections of
variables may be duplicated. A free use in a loop body counts as repeated,
so the compiler keeps shared work outside the loop. Fuel and initial state
are evaluated once.

Recording only whether a use is single or repeated prevents overflow in
nested loops. Applying substitutions together avoids [repeated scans of
long binding chains](../experiments/let-optimization/README.md).

### Working on shared Core

The interpreter consumes lazy `Term` values so it can skip unused branches.
Whole-program passes import terms into [Core.Dag](../src/Core/Dag.hs).
The interner assigns one local ID to each constructor and ordered list
of child IDs. Stable names save visits to shared Haskell inputs during
import. Only structural equality determines which nodes are shared.

Use `foldNodes` for a result determined by a node and its children, such
as a content hash or a logical tree size. Use `memoNodes` for a rewrite
that inspects a chain and interns its result. Each projection rewrite in
[Core.Opt](../src/Core/Opt.hs) can use this simpler cache because it
works with a fixed pair of operands.

Use `memoContexts` when the same node can receive different inputs.
Canonicalization, for example, keys a composition by both its node ID
and the suffix to append. The driver can make several queries and the
visitor can query children with new inputs. They share a cache for the
duration of the call. Keep the ID table and any parameters omitted from
the key fixed throughout that call. Effects in the visitor run only
on the first visit to a given key.

For compiled instructions, use `memoPlan`. It supplies the instruction
to the visitor and keeps the IDs local to the traversal. It uses
`memoWhen` to skip lookups for zero, projections and the empty sequence.
These operations can run on every visit. Pairs, loops, primitives and
nonempty sequences share results for equal inputs.

When a term contains only projections, zero and identities along a
right-associated chain, `simplePath` reads it directly. Growth analysis
pulls weights backwards along the path. Instruction lowering drops
identities and preserves the order of all other steps, including
projections after zero. A composition on the left can be a shared
prefix, so it goes through the general graph traversal.

[Core.Growth](../src/Core/Growth.hs) keys each certificate by node ID
and output weights. A pair adds the contributions of both children even
when the second lookup returns the same certificate. Stream analysis
keeps a separate cache of successor bounds so it can take the maximum
of the two branch bounds before combining them with other results.
See [weighted input paths](../proofs/weighted-paths.md).

When walking a composition backwards, use `splitComp` to keep a derived
conditional or loop together and retain the ID of the remaining chain.
This lets the analysis reuse a shared suffix across different prefixes.

[Core.Recurrence](../src/Core/Recurrence.hs) uses `compilePlan` to run
forwards on the same instructions as the predictor. Each summary depends
on the instruction ID, the input's logical shape and the magnitude bound
inherited from its parent. Admission and universal pricing use separate
caches. Each execution contributes its charges and contract uses, even
when two executions reuse the same summary.

An entry can prove a transfer for the loop that follows it. That proof
stays with the sequence, as does the second test of a conditional. Loop
bodies can still share summaries. Within one compiled plan, compare IDs
to check that two expressions agree. Across a caller and a separately
compiled contract, compare the instructions structurally with `CodePlan`
equality because the two plans assign IDs independently.

Use [`Backend.Arena.Graph.lowerTerm`](../src/Backend/Arena/Graph.hs) to
lower a Core step for execution. It preserves sharing through intrinsic
selection. Within each block, lowering looks up an instruction by its
plan ID, input reference and the most recent loop or choice result.
This lets a pair reuse a straight-line operand without walking it twice.
Each loop or choice starts a new segment, so a repeated control still
gets its own dispatch and allocation sites. Branch arms and loop bodies
inherit dominating simple operations but keep their own lookup tables.
The ordinary arena, checked arena, C bindings and compiled predictor
helpers all use this path.

### Native loop bodies

Native compilation of `.surface` files defaults to the
[self-hosted emitter](self-hosting.md#native-loop-sharing).
Saved Core, `--seed` and assembly listings use the Haskell x86-64
backend, which calls `lowerModule` in the same module. Each loop
owns its fuel, initial state and continuation. Its body is a closed
function of one state, returning the flag and next state. Lower each
distinct body once with calls at all nested loops, prune dead code,
then count call sites across the surviving functions. A body used
twice gets one definition, even if its two callers are themselves
shared. A private body with at most 1,024 local SSA definitions
(including parameters) can be inlined. This lets the optimizer remove
intermediate pairs in small loops and keeps large functions separate
during machine code generation.

The call target is a function number, separate from SSA references.
Closed graphs for the arena use `Void` as their target type. Native
functions are numbered in reverse Core plan order, with the entry at
zero. Each call goes to a higher index. The runtime reserves the sum
of all frame and fuel sizes per session and gives active functions
disjoint slices. Before a call, generated code publishes its remaining
instruction budget and the live registers at the call site. Collection
visits these suspended frames as well as the active frame. The caller
resumes with the remaining budget, or unwinds on a refusal.

The [x86 tests](../test/x86/Main.hs) include nested calls during collection,
wide fuel, rollback and a chain where each body calls the next twice.
Eighteen levels in that example compile to 20 functions with 39 loop
sites. See the [compiler measurement](self-hosting.md#native-loop-sharing)
for a larger example.

The optimizer keeps its IDs through up to three passes. An unchanged
root ends the pass sequence early. The printer numbers reachable nodes
in postorder with library definitions preloaded. The content store hashes
constructor tags and ordered child digests, so local IDs never affect
stored object names.

## Predicting resources

See [cost reports](optimization.md#cost-reports) for the fields in a
saved predictor and [plan selection](optimization.md#resource-ceilings)
for how the compiler compares alternatives.

### Intrinsic prediction

The `digits` predictor uses the same longest matching library terms as the
evaluator. It prices `add`, `monus`, `mul`, `lt`, `eq` and `divmod` using
`Core.Cost.primCV`. The generated file is still ordinary core. In Haskell,
use `Core.Report.predictor Digits WithAllocation step` for the extended
report.

The host prepares either predictor once with `Core.Eval.preparePredictor`.
It computes initial storage by walking compressed cells directly. The
portable core definition uses a worklist with logical node count as fuel.
See [initial storage](../experiments/InitialSpace.md) for measurements.
The host also recognizes the complete `spineInfo` definition and walks ordinary pairs
until it reaches the terminal numeral. It then computes the remaining
length and work directly. Long ordinary lists still require a traversal.

The interpreter also recognizes the fixed Core helpers that construct
and project storage descriptions and combine the reports from a pair or
sequence. At build time, [Core.PredictorHelper](../src/Core/PredictorHelper.hs)
uses the arena backend's graph lowering to remove redundant projections
and recover conditional branches. Template Haskell then generates
functions over Core values from those graphs. The helper definitions
in [Core.CostProgram](../src/Core/CostProgram.hs) supply both the portable
program and these functions. No arena session or runtime compilation is
required. See [per-record timings](../experiments/PlanSelection.md#what-changed-per-record).

For a repeat, the interpreter recognizes fixed groups of bindings that
account for the fuel test, the body result and the next loop state. It
matches each group independently, so an unfamiliar storage refinement
can still use the common accounting that follows. The program-specific
body runs only when the fuel test succeeds. The interpreter also
recognizes complete conditional expansions and computes digit thresholds
directly from the right-spine length. See [repeat accounting timings](../experiments/PlanSelection.md#accelerating-repeat-accounting).

`newlang eval` uses this path for saved predictors with valid metadata.
In Haskell, apply `preparePredictor` to the result of `parsePredictor` or
`predictor` and reuse the resulting function across input boundaries.
Ordinary step evaluation and measurement are unchanged. When the helper
is unrecognized the portable core scan still runs, which can be expensive
for large numerals. See [the experiment](../experiments/NumeralScans.md).
See [prediction performance](../experiments/PredictionPerformance.md) for host CPU,
heap and bound comparisons against direct execution.

### Generating large predictors

[Core.Library](../src/Core/Library.hs) uses the same lowering rules for
the interpreter and for predictor generation. The predictor computes
the instructions and report together for each distinct Core subprogram.
Different subprograms can lower to the same instruction sequence.
The compiler interns instructions by their child IDs and shares the
code that trims loop descriptions for identical demand masks.
If a pair uses the same child twice, both operands refer to that report
and both executions still contribute to the cost. The printer likewise
counts both edges. The CLI reuses the printer's counts for the logical
size and number of distinct nodes. See the [bootstrap measurements](../experiments/predictor-sharing/README.md).

`foldTermPlans` and `compilePlan` start fresh intrinsic-enabled builds
from the same immutable table of primitive definitions. When a caller
already has a graph, `foldPlans` adds the definitions to that graph's
ID space. Both approaches keep the instruction IDs available to
[Core.Demand](../src/Core/Demand.hs). For each loop, the backward pass
caches the input demand by instruction ID and the full output mask.
Two masks with the same number of splits can demand different fields.
All refinements of the loop share these results, including failures.
Primitive definitions use separate tables because their IDs are local.

Field demand can grow exponentially while moving backwards through nested
loops. The compiler permits up to 4,096 field splits in an intermediate
demand. If a refinement exceeds this limit, the last complete mask stands.
If the first pass exceeds it, the predictor retains the aggregate caps for
fuel and state. This can loosen the space bound (Appendix B.6).

### Collective storage in loops

Both predictors can bound a collection of elements once while a loop
moves them between fields. The compiler checks which cells can come from
the initial group and which can be newly allocated. For example, `monus`
can create a fresh numeral tail while retaining only existing elements.
A missing proof leaves the conservative field bounds in place.

The `digits` predictor uses the Recurrent policy. It skips group setup
for repeats whose body always returns a literal zero flag, including the
one-shot branches used to implement conditionals. Those branches still
contribute to the proof for any enclosing loop. The reference predictor
also considers one-shot bodies with fewer than 4,096 instruction nodes.
Beyond that size it skips the optional group proof for those bodies,
which can also loosen the space bound. See the [policy comparison](../experiments/DigitsGroups.md).

## Module guide

Clause numbers refer to the [specification](../spec.txt). The [Surface](../src/Surface)
modules check the source and lower it to [Core](../src/Core). The
[backends](../src/Backend) prepare it for execution.

| Module | Spec | What it does |
| --- | --- | --- |
| `Core.Term`, `Core.Value` | 2, 3 | terms, values with zero-spines stored as integers |
| `Core.Syntax`, `Core.Dag` | 3, 6.6a | shared control encodings, structural interning and graph traversals |
| `Core.Eval` | 3 | value semantics, optionally with intrinsics |
| `Core.Library` | 7, A | defining terms, intrinsic recognition and native meanings |
| `Core.Cost` | 6, 7 | the reference machine (exact time and space), and the `digits` model |
| `Core.CostProgram` | 14, B | the reference and intrinsic cost translations |
| `Core.Report` | 14.1 | model metadata, report layouts and named bounds |
| `Core.Selection` | 16.1–16.4, 16.7 | compare reports, check ceilings and certify finite domains and inductive stream contracts |
| `Core.Symbolic`, `Core.Recurrence` | 16.5–16.6 | prove bounds for all inputs and reuse traversal contracts |
| `Core.Content`, `Surface.ProofCache` | 17 | identify Core terms and reuse checked artifacts |
| `Core.Demand` | B.6, B.7 | loop descriptions and storage shared across fields |
| `Core.Build`, `Core.Opt` | | variables to point-free terms, peephole simplifier |
| `Core.Text` | 3.5 | `.core` files, with repeated subterms named |
| `Surface.Parser`, `Lexer` | | [surface syntax](../surface-language.md) |
| `Surface.Resolve` | 13 | lexical resolution, shadowing and unused warnings, recursion detection |
| `Surface.Typed.Optimize` | 4.1–4.3, 9.13, 9.16 | recognize checked mapping laws and propose a rewritten step |
| `Surface.Plans`, `Surface.EGraph` | 4.4–4.6, 17.4 | reuse and combine checked equivalences |
| `Surface.Elab` | 9, 10, 13 | specialization by partial evaluation, match compilation, contracts as obligations |
| `Surface.Prove` | 12 | symbolic execution with linear arithmetic, the six floor rules |
| `Surface.Linear` | 12.2 rule 5 | exact feasibility of linear inequalities over naturals |
| `Surface.Descent` | 11.2 | track projection paths and branch facts at recursive calls |
| `Surface.Transition` | 9, 11 | recursive calls, fixed environments and parameter assignments |
| `Surface.Termination` | 11 | measure dependencies, recursive groups and structural descent |
| `Surface.Lower` | 11 | recursion to `repeat` with fuel, explicit stacks, threaded size bounds |
| `Surface.Interp` | | direct interpreter of the intermediate form, for testing |

## Testing

Run `cabal test` for the complete suite or name a suite, for example
`cabal test arena-test`. The [module test runner](store.md) checks
tests written in newlang itself.

| Cabal suite | What it checks |
| --- | --- |
| [newlang-test](../test/Main.hs) | Core evaluation, simplification, intrinsic definitions, serialization, cost bounds and [surface cases](../test/cases) |
| [lexer-test](../self-host/Check.hs) | Token and layout agreement with the seed, Unicode classes and raw requests |
| [parser-test](../self-host/ParserCheck.hs) | Bootstrap modules, list patterns, applications, nested cases and conditionals, positions and diagnostics |
| [resolver-test](../self-host/ResolverCheck.hs) | Forward references, case arm scope, argument paths, duplicate and unbound names |
| [typecheck-test](../self-host/TypeCheckTest.hs) | Step signatures, helper specialization, branch types, list traversal, diagnostics and work limits |
| [inference-test](../self-host/InferenceCheck.hs) | Module interfaces, inference and outstanding obligations |
| [frontend-test](../self-host/FrontCheck.hs) | Verified first-order programs, execution, rejection and rebuilding the front end |
| [build-test](../self-host/BuildCheck.hs) | Module bundles to Core, predictor bounds, example comparisons and the full compiler rebuild |
| [coregen-test](../self-host/CoreGenTest.hs) | Bootstrap Core tables, sharing, file round trips, tail recursion and execution against the seed |
| [report-test](../self-host/ReportTest.hs) | Bootstrap digits reports, step and predictor headers, agreement with seed translation and measured bounds |
| [linear-test](../test/linear/LinearChecks.hs) | Solver feasibility against exhaustive search in bounded integer boxes |
| [arena-test](../test/arena/Main.hs) | Collection, slot reuse, resource limits and rollback on read, write and flush failures |
| [checked-test](../experiments/CheckedStudy.hs) | Admission, prediction and state recovery in checked sessions |
| [cli-test](../test/cli/Main.hs) | Backend selection, record handling, [prelude examples](../test/prelude) and cache invalidation |
| [bindgen-test](../test/bindgen/Main.hs) | Generated host interfaces and codecs |
| [x86-test](../test/x86/Main.hs) | Native code generation and execution against the evaluator |

For random Core terms and [surface programs](../test/cases), the tests
compare the cost program's bounds with measurements under both models.
The direct interpreter checks obligations at runtime and serves as a
reference for the compiled step. Storage tests include shared cells
and separately allocated equal elements.

The [resource prediction proof](../proofs/resource-prediction.md) explains why
the Reference and Digits rules bound a whole step and lists the assumptions
behind the implementation. Run `sh experiments/run-description-checks.sh`
to check intermediate descriptions and peak storage with retained inputs.

On x86-64 Linux, `nix flake check` also runs the [Bend proofs](../proofs/bend/README.md).
These cover a model of iteration, branching, loop fusion, structural
lowering and Reference time and allocation. Separate checks compare
the model with the Haskell compiler and arena.

## Language and cost conventions

* **Annotations** use `::` to check a domain or refinement. Use
  `assert p e` to prove a local condition and return `e`.
* **Equality** uses `==` for naturals and `same` for raw trees. For
  declared data, `deriveEq` takes a description and explicit field
  comparisons. See [Change](../examples/surface/Change.surface).
* **Constructor layout** at the host boundary uses `(tag, [fields])`
  for tagged sums. The [game](../examples/tictactoe.surface) decodes host
  inputs and encodes outputs explicitly.
* **The step's parameter** is taken to have the shape `((ns, ni), (s, i))`
  with `ns` and `ni` numerals, since the host guarantees it (8.2, 8.4).
  Nothing is assumed about `s` and `i`.
* **A `let` is recursive** (13.7), so `let i = i + 1 in ...` is a cyclic
  definition and an error.
* **The `digits` cost model** (7.3) charges each intrinsic one unit plus
  its work and allocation. The work table in `Core.Cost` counts ordinary
  pairs on a spine and binary digits in its terminal numeral.

* **The simplifier can change space slightly** in either direction, because
  frames hold different values. It never increases reference time in the
  tests, and it runs before the cost program is derived, so bounds stay
  sound.

## Current limits

* First-class modules. Use imports and pass individual operations as
  static arguments.
* General inference for computed measures. After structural descent and
  specialization retries, the seed tries the `Nat` and `Positive`
  parameters of an unbounded, directly recursive instance. It
  adds a decrease check before every self-call, including proof-only
  calls. A trial checks the body on arbitrary arguments. The ordinary
  prover checks the chosen program again before lowering. For computed
  ranks or measured mutual recursion, use `decreasing`.
* Proofs of partial operations (9.5) can use facts from unfolded callers
  and one level of recursive function. A recursive caller that
  relies on a callee's partial match needs a stated contract.
* Rule 6 tries one folded result at a time. Arithmetic predicates may
  capture the function's arguments and use primitives and prelude
  `length`. Unrelated captures, arbitrary recursive helpers in arithmetic
  expressions and stronger invariants can still require a stated contract.
* The interpreter offers a best-effort prediction timeout. A proven
  cutoff relating prediction work to the step budget remains open (14.6).
* Physical time and memory guarantees (§15.1) for the arena and native backends.
* Local `where` bindings, pattern guards and as-patterns.

## Implementation studies

These reports record measurements and design decisions at the time
of each experiment. For current behavior see the [execution guide](execution.md)
and the [specification](../spec.txt).

| Topic | Reports |
| --- | --- |
| Proving obligations | [Prover performance](../experiments/ProverPerformance.md) · [Branching](../experiments/Branching.md) |
| Execution | [default backend](../experiments/DefaultStudy.md) · [execution](../experiments/ExecutionStudy.md) · [execution profile](../experiments/ExecutionProfile.md) · [dispatcher](../experiments/DispatcherStudy.md) · [shared dispatch](../experiments/SharedDispatch.md) |
| Arithmetic and allocation | [division](../experiments/DivisionStudy.md) · [decimal](../experiments/DecimalStudy.md) · [limb](../experiments/LimbStudy.md) · [instruction and allocation](../experiments/CellStudy.md) |
| Prediction and code generation | [prediction performance](../experiments/PredictionPerformance.md) · [native prediction](../experiments/NativeStudy.md) · [structured graph](../experiments/GraphStudy.md) · [value lifetime](../experiments/LifetimeStudy.md) |
| Arena storage and control | [root map](../experiments/RootStudy.md) · [fixed-capacity evaluator](../experiments/ArenaStudy.md) · [arithmetic](../experiments/WorkspaceStudy.md) · [scratch bank rotation](../experiments/BufferedRotation.md) · [control](../experiments/ControlStudy.md) |
| Hosting and collection | [boundary](../experiments/BoundaryStudy.md) · [stateful arena host](../experiments/HostStudy.md) · [reclamation](../experiments/ReclaimStudy.md) · [collection pause](../experiments/PauseStudy.md) · [static collection](../experiments/StaticStudy.md) · [loop field](../experiments/FieldStudy.md) |
| Arena integration | [arena integration](../experiments/ArenaIntegration.md) · [conformance](../experiments/ArenaConformance.md) · [arena prediction](../experiments/PredictionStudy.md) |
| Storage across instructions | [survivor](../experiments/SurvivorStudy.md) · [survivor windows](../experiments/WindowStudy.md) · [spaced root-sum](../experiments/SumWindowStudy.md) · [scheduled root-sum](../experiments/SiteWindowStudy.md) · [straight-line block](../experiments/BlockStudy.md) |
| Subtree descriptions | [compressed subtree](../experiments/SurveyStudy.md) · [child reuse](../experiments/ChildStudy.md) · [tail projection](../experiments/TailStudy.md) · [nested head](../experiments/HeadStudy.md) |
| Control flow | [conditional predictor](../experiments/BranchStudy.md) · [join](../experiments/JoinStudy.md) · [repeat](../experiments/RepeatStudy.md) · [loop state](../experiments/StateStudy.md) |
| Traversal costs | [traversal profile](../experiments/ProfileStudy.md) · [suffix count](../experiments/CutStudy.md) · [joint survey](../experiments/JointStudy.md) · [branch demand](../experiments/DemandStudy.md) |
| Projections | [right-child](../experiments/RightStudy.md) · [left prefix](../experiments/PrefixStudy.md) · [conditional return](../experiments/ReturnStudy.md) · [list head](../experiments/FlatStudy.md) |
| Loop fuel and numerals | [fuel reuse](../experiments/LinkStudy.md) · [numeric head survey](../experiments/FrontStudy.md) · [numeral width](../experiments/WidthStudy.md) |
| Collective storage | [Policy comparison](../experiments/DigitsGroups.md) · [Reproduction script](../experiments/run-digits-demand.sh) |
