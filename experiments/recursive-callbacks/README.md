# Structural descent through a recursive callback

**The compiler now tries bounded unfolding of short, known inputs after
the existing termination checks fail.** The bootstrap keeps its explicit
work list for the runtime loop. The two examples below have different
limits on what the compiler can prove and execute.

From the repository root, run the following checks.

```sh
cabal build exe:newlang
bin=$(cabal list-bin exe:newlang)
"$bin" check experiments/recursive-callbacks/Direct.surface
"$bin" check experiments/recursive-callbacks/Fold.surface
"$bin" check experiments/recursive-callbacks/Nested.surface
```

[Direct](Direct.surface) and [Fold](Fold.surface) apply the same function
once to the same argument in the nonempty case. Both pass now. At
`ccbcace`, Fold failed with `cannot bound the recursion of @Fold.walk`.
Replacing `[()]` with `[]` also failed even though that version never
invokes the callback. [Nested](Nested.surface) still fails as expected.

## What the seed sees

The [specializer](../../src/Surface/Elab.hs) specializes recursive
functions by the code of their function arguments. It leaves the list
argument of `foldl` dynamic. A first-order version with a local copy
of the prelude equations and the unit represented by zero has three
calls inside one recursive group.

| Call | Argument that decreases | What happens to the other argument |
| --- | --- | --- |
| `walk` to `foldl` | The captured `ys` is a strict tail | The fold starts with a constant singleton |
| `foldl` to `walk` | None | The captured `ys` is passed unchanged |
| `foldl` to `foldl` | The list being folded | The captured `ys` stays unchanged |

The [termination checker](../../src/Surface/Lower.hs) requires a strict
subterm on every call for structural descent. The capture keeps its
value, but the call back to `walk` passes it at the root of a new
parameter. No parameter assignment works for all three calls.

## Comparing the retries

Run `sh experiments/recursive-callbacks/check.sh` from the repository
root with `ccbcace` available in Git. The script compares the elaborator
at that revision, the [prototype](unfold.patch) applied to it and the
current compiler. It builds both older variants in a temporary directory.

The prototype runs only if the ordinary specialization and the
[match retry](../match-specialization/README.md) both leave a group
without a bound. It considers calls between the affected specializations
while match splitting is enabled. The helper must take a function
argument, have no decreasing clause and first match a known right spine
of at most eight pairs. The heads may be dynamic. This is a general
pattern test with no special treatment of prelude names.

The retry uses the ordinary nonrecursive clause matcher for that call.
It keeps argument evaluation, checks the helper's body and exposes the
callback at the caller's original binding site. It allows 32 such
expansions per elaboration, including base cases. The integrated version
keeps both limits. If expansion fails, exceeds the budget or still leaves
unbounded recursion, the original IR goes to verification.
Successful expansion still needs the ordinary proof and fuel checks.

The integrated retry also excludes helpers with independent contract
obligations. It limits IR emitted during expansion to 1,024 statements
per elaboration. In the [regression tests](../../test/Main.hs), a
five-element fold can expand a callback with eight additions, while a
callback with 256 additions exceeds this limit. Neither case approaches
the 32-call limit.

| Test | Prototype and integrated result | Step tree nodes |
| --- | --- | ---: |
| Direct call | Accepted | 134 |
| Singleton `foldl` and `foldr` | Identical Core to the direct call | 134 |
| Empty fold | No callback call remains | 84 |
| Two elements | Two calls on the same tail, exponential fuel warning | 540 |
| Singleton with a runtime head | Accepted, the callback uses the head | 232 |

[Retry.hs](Retry.hs) checks the step and next state in the IR interpreter
and compiled Core on six numerals and two mixed trees. For two calls per
tail the outputs on inputs 0 through 5 are 1, 2, 4, 8, 16 and 32.
Eight elements pass and nine exceed the spine limit. Sixteen singleton
folds fit the expansion budget and seventeen exceed it. A dynamic list
and recursion on the original argument still fail. Assertions in the
callback, a discarded list element and the initial value of an empty
fold still fail for the expected reason.

Across 87 files in `test/cases`, all three versions gave identical errors or
identical warnings and fingerprints of the checked and erased IR. This
experiment uses uncached compilation. Integration bumped the specialization
and prelude cache versions. Checking Fold twice with the same store reuses
both the specialization and the proof of `walk` on the second run.

## Self-hosted compiler

At the call to `foldl`, the compiler has already allocated `[()]` once.
Queueing the fold replaces the list and the captured `ys` with fresh
parameters. That loses both the length of the list and the fact that
`ys` is a strict tail of the argument to `walk`.

On a descent failure, [Verify](../../self-host/Verify.surface) selects
the specialization keys in recursive groups with at least two instances.
[Calls](../../self-host/Calls.surface) retries calls to those instances
while compiling instance bodies. The helper must take a closure, have
no contract or measure header and inspect a short known input at the
first discriminating pattern of its first clause.

During the retry, [runtime values](../../self-host/Closures.surface)
can carry two known fields alongside the atom that holds the pair.
Tuple syntax and `Cons` build this representation. A variable binding,
a capture, a projection or a pattern match can reuse those fields.
Flattening still sends the atom alone across a recursive call boundary.
Learning a pair's shape never changes a specialization key.

[Match](../../self-host/Match.surface) follows the right fields for up
to eight cells. A numeral counts as that many cells. Heads may be
dynamic. The arguments have already run, so selecting a clause neither
repeats their evaluation nor drops checks on ignored values. The
callback passes the original tail to `walk`. The verifier checks the
whole rebuilt program, including proof-only calls, before the backend
uses its new ranks.

Two experiments shaped the retry.

* Selecting by helper name let seventeen unrelated singleton folds in
  another function exhaust the budget. Using the queue's key distinguishes
  the callbacks, even if the retry renumbers the instances.
* Expanding a local fold with its captures alone lost the recursive name
  on the second call. Queuing and expanding now share the same rule for
  restoring the local group.

The retry shares 32 calls, including base cases, and 1,024 fresh
registers across expansions. The outermost expansion accounts for
nested calls once. The seed budgets statements instead, so the cutoffs
can differ. A list of runtime length needs a separate
[nested recursion proof](../../docs/self-hosting.md#bounded-nested-recursion).
Self-host now tries that proof on the rebuilt program and can fall
back to the original program if the retry fails.

Run `cabal test build-test` for the [self-hosted regressions](../../self-host/BuildCheck.hs).
The tests compare both artifact identities with direct recursion, check
the result and measured costs of two calls per tail, and exercise strict
arguments, an unused callback and failures of descent.

### Keeping known fields across branches

An earlier retry searched the current block for the instruction that
defined a register. It failed on both of these variations of
[Fold](Fold.surface).

* Bind `xs = [()]` before an `if` and fold over `xs` in both arms. The
  definition is in the parent block.
* Pass `if null ys then [()] else [()]` directly to the fold. The
  defining instruction is a `Choose`.

Storing the fields on values handles the first case directly. In the
second, [joining the arms](../../self-host/Emit.surface) retains a
common atom or, when both arms are pairs, joins their fields to a depth
of eight. Registers are unique throughout the program. A field that
differs between arms is projected from the result of the choice, so a
branch-local register cannot escape. A singleton and a two-cell list
have no common known length and still fail the retry.

The same rule works when the heads differ. Self-host accepts this
variation, which the seed still rejects for lack of a descent proof.

```haskell
walk [] n = n + 1
walk (_:ys) n = foldl (\r a -> walk ys (r+a)) n
                     (if null ys then [n+2] else [n+5])
step (_, (s,i)) = (s,walk (forest i) 0)
```

For inputs of length zero through four, the outputs are 1, 3, 13, 33
and 73. Each nonfinal step doubles the accumulator and adds five.
The final step doubles it and adds two, then the base case adds one.

A separate experiment gave a copy of `foldl` the signature
`(Nat -> Nat -> Nat) -> Nat -> List Nat -> Nat` and folded over `[0]`.
The seed's [type checker](../../src/Surface/Typed/Check.hs) erases the
signature. Self-host retains it for an [independent proof](../../self-host/ProofRoots.surface)
and allows the concrete call to expand. Changing the helper to recurse
on its original argument still fails that proof, even for a client
that only calls it on `[]`.

## Where it arose

The bootstrap [origin analysis](../../self-host/ReportOrigins.surface)
visits a nested loop body repeatedly until joining the next set of facts
stops changing the current one. [Nested](Nested.surface) isolates the
shape of that recursion. `walk` goes down a tree while `repeatN` counts
down the number of callback invocations. The seed rejects this program
too. The inner count comes from the evolving accumulator. Even a proof
that these two arguments decrease lexicographically would leave a fuel
problem. Passing a separate runtime count unchanged through every
callback gives the self-hosted compiler the missing invariant.

### Why the general case exceeds Core

Let `F(k,x)` be `walk` on a chain of `k` branches ending in a leaf,
with initial value `x`. The equations give

```text
F(0,x)   = x + 1
F(k+1,x) = apply F(k,_) to x, x times
```

The first two levels above the leaf yield `2x` and `x * 2^x`.
For inputs at least two each level is increasing in its argument, and
moving up a level strictly increases the result.

Every primitive recursive function is bounded by some fixed level
`F(k,m)` where `m` is the maximum of two and all its inputs. To see
this, induct on the construction of the function.

* Zero, successor and projections fit at level zero.
* For composition, take the largest level of the functions involved.
  Two applications at this level bound the inner results and the outer
  result. One higher level allows at least two applications.
* For primitive recursion, use the larger level of the base and step
  functions. There are at most `m + 1` applications, including the base.
  Moving up two levels permits at least `2m` applications since the
  second block starts with a value at least `m`.

A program could build a chain of length `n` and call `walk` on it with
initial value `n`. Its output `F(n,n)` exceeds every fixed level on
sufficiently large inputs. This contradicts the bound above for any
single Core term, by [spec §3.7](../../spec.txt). A rule accepting
arbitrary nested callbacks on the strength of those two local decreases
would therefore change what the language can express.

### A budget for the compiler

The bootstrap stores continuations and loop states as data. Each
candidate group gets 4,096 transitions, including visits to nested
loops. Exhaustion reports status 4 before publishing a predictor.
An alternative for this particular analysis would need a Core-computable
bound on all those visits together. The diagonal argument concerns
`Nested` and leaves room for such specialized bounds.

## Checking the workaround

[GroupChecks.hs](GroupChecks.hs) compiles the bootstrap examples and
valid step cases through the newlang front end. It extracts distinct
loop bodies from the seed's execution plans and compares the inferred
groups, including which fields need their whole storage. With zero fuel,
only the immediate decision for a one-shot arm can succeed.

```sh
cabal exec -- runghc -package-id=newlang-0.1.0.0-inplace-internal -iself-host experiments/recursive-callbacks/GroupChecks.hs
cabal test report-test
```

The first check covers 58 distinct loop bodies. The second compares
the complete cost terms for the recursive list sum and other examples.
