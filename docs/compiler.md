# Compiler internals, testing and limits

The [self-hosted compiler](self-hosting.md) handles source for every
command. Use `telomare check App.tel` to verify the bundle and
`telomare ir App.tel` to inspect the verified first-order program.

The rest of this page describes the Haskell reference implementation.
The test suites use it for independent comparisons with self-hosted
results. It shares parsing and specialization with the
[bootstrap translator](self-hosting.md#how-the-cli-gets-its-compiler).

## Reference compilation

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

The [specializer](../self-host/seed/Surface/Lower.hs) matches the fields in both
cases. If the row is exhaustive, a failed match represents an impossible
encoding and produces no proof obligation. Otherwise the prover must
still rule out failure. The same rule applies when more arguments await
the result of the lambda. Only successful matches receive those arguments.

### Applying a match result

An exhaustive `case` or named function may still need a fallback for
encodings outside its input type. The type checker marks that fallback
with `EUnreachable`. In `(case p of (x,_) -> extendTree x) y`, only the
real arm receives `y`. Applying an ordinary zero there would fail
during specialization whenever the compiler could not see the pair.

For a data result, the specializer emits zero on the impossible path.
For a function result, an impossible path leaves just one static
function. The specializer retains its projections and checks, so a
later call can use the captured fields. For a partial lambda pattern
or a partial helper, the unmatched path emits a failure and supplies
no result. The prover
must rule it out at the original application, even if the function is
never used. Further arguments cannot be applied on a failed path.

When an `if`, a `case` or a helper's clauses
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
partial applications.

### Matching numeric literals

[Type checking](../src/Surface/Typed/Environment.hs) marks a literal
pattern as `PCheckedNat` after unification with `Nat`. This includes the
code points in a string pattern. [Elaboration](../self-host/seed/Surface/Lower.hs)
can then compare the scrutinee with a literal in one test. Zero uses the
existing zero test. Positive literals use the same equality operation as
`==`. A known numeral selects matching rows at compile time.

On a hit, remove that test from all rows with the same literal and
discard rows with other literals in that column. On a miss, discard only
the rows with that literal. Keep variables and wildcards in both branches
in their original order. The rest of a row can still fail.

This works only for columns whose refutable patterns are all checked
numeric literals. The equality primitive compares right-spine lengths, so it would
accept the raw tree `(1,1)` as the numeral `2`. Tree patterns and constructor
encodings still use structural tests.

### Sharing the remaining clauses

A variable or wildcard survives both sides of a structural test. When
successive clauses inspect different fields, compiling the remaining
clauses at every failure can multiply the size of the decision tree.
[`matchRows`](../self-host/seed/Surface/Lower.hs) can instead test the first row
as a Boolean and compile the remaining rows once on failure. On success
it matches only the paths to bound variables. These pair tests let
structural descent see the parents of each recursive argument.

The extra branch is reserved for dynamic matches that test both fields
of a pair and look further inside one of them. A later row must accept
the whole column, and each later pattern in that column must have a
way to miss the first. Otherwise the ordinary matcher can discard
shadowed clauses or specialize known fields. Simple list prefixes
retain their direct tests.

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
Projection can generate many constraints
and large coefficients can require many cases. When a
function with no contract of its own (say `map`) has obligations that depend
on its caller, it is verified at each call against the facts known there.
The prover processes callees first and retries a mutually recursive group
when another member needs caller facts. This lets a guard justify an
assertion through several recursive helpers.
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
captured singleton
even if the initial accumulator happens to be the very same list.

For changing state, induction tracks spine bounds, linear relationships
between arguments and the shape of folded results such as
`map forest xs`.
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
of the loop behind `reverse`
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
`cabal test --offline obligation-test` to test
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
propagates facts through computed guards.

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
A computed bound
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
structural descent for `f`, even when `n` is zero.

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

The [prefix parser](../examples/surface/PrefixTree.tel) reads two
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
group.

In the Haskell IR, `RCall` carries `[Maybe CallOrigin]`. An `Origin`
denotes one exact projection. A path in a `CallOrigin` identifies a
strict subtree containing the argument on its right spine, possibly
at the root of that subtree. Only exact projections can be substituted into code.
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
[argument for field tracking](../proofs/termination.md#following-constructed-fields).

### Specializing matches and callbacks

The elaborator can also try moving an immediate match into its producer.
This can separate two child paths into distinct call sites. It can
also eliminate the temporary view, so groups that needed the full
analysis remain eligible for this optimization even after all calls
have a bound.

For groups that still lack a bound, including proof-only calls, the
elaborator can unfold a recursive helper at the call site.
This lets a callback use a child of the caller's
argument directly. The compiler checks each candidate for guarded
descent again before accepting it.

The helper must take a function argument and have no contract or
termination measure. Its first pattern test must inspect a known right
spine of at most eight pairs. The heads may be dynamic. The final retry
allows 32 expansions including base cases and 1,024 IR statements emitted
during expansion, shared across the entire elaboration. It uses the
ordinary clause matcher and preserves checks in the arguments and body.
If neither retry produces a program that passes termination checking,
verification sees the original program. All ordinary proof and termination
checks apply to the selected program.

### Execution after verification

[Surface.Compile](../src/Surface/Compile.hs) checks the full program.
[Surface.Image](../src/Surface/Image.hs) accepts a verified entry, erases
proof statements and drops functions unreachable after erasure. It
resolves each lexical reference to a slot and ties recursive calls once
per session. The CLI embeds a serialized image of BuildMain at build time.
The encoding is private. Only the compiler reads images it created.

The independent [interpreter](../src/Surface/Interp.hs) executes the
original named bindings, checking assertions and assumptions as it goes.
Differential tests compare complete transitions, including the saved
state, against both erased evaluation and emitted native code. These
comparisons allow two programs to use different helper functions or
guards while agreeing at the boundary.

The self-hosted [native plan](self-hosting.md#native-loop-sharing)
represents recursive calls as transfers and pending work as frames.
The compiler shares the plan before emitting the step and its forecast.
The [resource argument](../proofs/native-recursion.md) describes their
relationship. See the [test commands](../README.md#development) and
[rebuild procedure](../self-host/README.md) for reproduction.
