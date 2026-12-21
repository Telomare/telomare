# What should a surface definition promise?

This review records experiments on the compiler at `8fc08d0`. Since then
both compilers have adopted the [narrower recursion rule](#a-smaller-change-worth-trying-first)
and stopped publishing inferred conditions. An unannotated helper
keeps its proof obligations at each use. Public contracts must be explicit.
See the [current language rules](../surface-language.md#recursion-and-representations)
and [proof requests](self-hosting.md#independent-proofs). The examples
and measurements below describe the original experiments.

**I would make a function body available for specialization by default and
require a universal proof when the author makes a promise.** Recursion by
itself need not make that promise. Keep one rule for programs and libraries.
First make the current obligations explicit so we can tell exactly which
ones a change would drop.

The narrow experiment below cut self-build instruction count by **52.7%**
and produced identical step and predictor output. It saved less than 1%
on the three example builds. It also barely changes the amount of compiler
code. The better opportunity for simplicity is to stop inferring the
meaning of a declaration from the syntax of its body.

## A symptom in both compilers

Try checking these files separately.

```haskell
bad n = 12 % 0
step = snd
```

```haskell
bad n = let q = 1 in 12 % 0
step = snd
```

Both the seed and self-host reject the first and accept the second.
Calling `bad 2` in the second program or giving it a `Nat -> Nat`
signature restores the rejection. The seed's `types` prints
`bad : a -> Nat` for the accepted version. A similar change turns
the rejection in `PrivateGuard` into acceptance.

```haskell
export (divide)
hidden n = n > 2
divide n m = if hidden n then 10 % m else 0
```

Insert `let q = 1 in` before the `if`. Now both accept the module.
With `step` added and exported, both still reject `divide 3 0`.
This is evidence of an inconsistent declaration boundary. These examples
didn't produce unsafe executable code.

The seed [suggests preconditions](../src/Surface/Typed/Conditions.hs)
from a fragment of expressions. Self-host [looks for guards](../self-host/Promises.surface)
in simple clauses and asks if a condition mentions parameters or hidden
names. Both walks stop at the `let`. Whether a heuristic finds a candidate
can decide whether the compiler even requests a proof. Extending each walk
to handle one more binder would leave the underlying problem intact.

## Where the work goes

[Bundle](../self-host/Bundle.surface) already follows imports from the entry
and Prelude. [Specialize](../self-host/Specialize.surface) already discovers
recursive instances on demand. In between, [Pipeline](../self-host/Pipeline.surface)
checks the module graph, then [Promises](../self-host/Promises.surface)
selects separate proof roots. A root starts a fresh specialization plan,
drains its pending instances and runs verification. Even two independent
proofs that use the same helper can repeat that work.

The following counts are **millions of executed register instructions** in
a temporary Core runner. Each column is a difference between runs stopped
at successive boundaries. This is a measure of work in one implementation,
not elapsed time or a bound from the predictor.

| Request | Read request, load and parse | Infer and link | Independent checks | Specialize and verify step | Emit both artifacts | Total |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Check `step = snd` | 131 | 366 | 850 | <1 | — | 1,347 |
| Build `CheckedCounter` | 164 | 380 | 852 | 1 | 41 | 1,438 |
| Build `TreeFolds` | 166 | 398 | 858 | 4 | 44 | 1,470 |
| Build `Lawful` | 164 | 397 | 966 | 11 | 45 | 1,585 |
| Build `BuildMain` | 1,595 | 4,698 | 56,161 | 17,542 | 14,103 | 94,098 |

Two different optimizations follow.

* **Small clients.** Skipping just Prelude's independent checks reduced
  `step = snd` from 1,347 to 501 million instructions. In a separate
  two-file check of `step (_, (s,i)) = (s,i)`, blanking only the 41
  top-level laws in Prelude lowered 1,255 to 530 million. Interface laws
  and implementations remained. This makes proving the exact shipped
  Prelude once attractive. Blanking laws would be an unsound way to do it.
* **Self-build.** Skipping Prelude's checks saved under 1%. Independent
  checks across the whole build took about 60%. Keeping only law and
  implementation roots plus the concrete program took 39,511 million.
  That experiment abandons other promises. It gives a sense of the cost
  outside the laws even though recent bugs have concentrated there.

Source size tells a different story. The static import closure of
`BuildMain` includes 64 of 84 self-hosted surface files, 7,829 of 10,465
lines before libraries. Grouped by primary responsibility, 1,318 lines
read source, 1,803 handle scope and typing, 647 deal directly with
interfaces and equations, 1,395 link, specialize and arrange proofs,
1,238 verify and establish descent, 1,392 build Core and reports, and
36 implement a shared traversal. These are whole-file counts. Features
cross these boundaries.

There are no interface, implementation or law declarations in those 64
files. They still depend on libraries that use those features. Removing
independent checks would leave most of the compiler in place, including
the very same verifier needed for a concrete program.

## Which roots are necessary?

| Source | Proposed obligation |
| --- | --- |
| Every imported module | Resolve names, check scope, kinds, types and visibility for all declarations. Keep checking the input protocol and duplicate files. |
| `step`, if present | Verify the specialized program for **every** raw state and input, including resumed state. |
| Strict initialization | Check evaluated expressions even when their results are discarded. Creating a closure need not invoke it. |
| Complete signature, contract or explicit measure | Check independently at arbitrary admissible arguments, including callbacks. |
| Law or implementation | Check the declaration, methods and inherited obligations independently, even when unused. |
| Other function body, including a recursive one | Typecheck now. Check each demanded specialization from any root above. Never assume termination or a postcondition just because the type was inferred. |

Reachability here is conservative. Include the computations in assertions,
preconditions, postconditions, measures and law proofs before erasure. A
function passed to `const` and ignored need never be called. A call bound
by a strict `let` still needs proof even if its value is ignored. Once a
recursive instance is demanded, check its whole recursive group under
the existing rules. There is no promise to solve exact value reachability.
Do this on the original source before considering rewrites
([spec](../spec.txt) §§4.1, 5.2, 9.4–9.10, 11–12).

Checking only the executable loses useful guarantees even **for used code**.
Both of these programs passed the experiment that omitted all independent
checks. Both fail today.

```haskell
bad :: Nat -> Nat
bad x = 12 % (x - 1)
step (_, (s,_)) = (s,bad 2)
```

```haskell
implementation broken :: Functor List where
  fmap _ _ = []
step (_, (s,i)) = (s, fmap broken id [i])
```

The first call is safe, but the signature also promises safety at 1.
The second executes safely and breaks identity on every nonempty list.
Even following references to both definitions would miss the distinction
between executing a method and proving a law about it.

## A smaller change worth trying first

I changed one decision in a temporary copy of `Promises.check`. In the
branch that requests an independent proof, replace

```haskell
required || rec || (ar == 0 && arity ty == 0)
```

with

```haskell
required || (rec && ar == 0) || (ar == 0 && arity ty == 0)
```

This removes only the automatic proof for a recursive function with
parameters. It keeps `guardRisk`, nullary checks, signatures, headers,
laws, generated methods and ordinary verification of every specialization.
It does **not** implement the whole proposal.

| Build | Current, millions | Narrower rule, millions | Reduction |
| --- | ---: | ---: | ---: |
| `CheckedCounter` | 1,438 | 1,427 | 0.78% |
| `TreeFolds` | 1,470 | 1,457 | 0.86% |
| `Lawful` | 1,585 | 1,573 | 0.71% |
| `BuildMain` | 94,098 | 44,540 | 52.67% |

All four build replies were byte-identical to the originals. The compiler
is an unusual client. Only ten explicit function signatures and two
`decreasing` headers occur in those 64 modules. Code that makes more
promises may keep much more of the cost.

Using `spin x = spin x`, both compilers today reject all of these cases.

| Use of `spin` | Narrower rule |
| --- | --- |
| Unused, public by default or hidden by `export (step)` | Accept |
| The entire contents of a library | Accept |
| Imported from that library and unused | Accept |
| Imported and called by the client's `step` | Reject |
| Passed uncalled in `const i spin` | Accept |
| Unused, with `spin :: Nat -> Nat` | Reject |
| Output of `step` or right side of a discarded strict `let` | Reject |
| In an unused constant `c = spin 0 + 1` | Reject |
| In `law fails n = spin n == 1` | Reject |

The variant also rejected the broken functor, false signature and an unused
false postcondition. With `go 0 = 1` and `go n = go n`, it still rejected
a program whose only call was `go 0`. The current instance abstracts runtime
arguments. Changing the roots does not make the verifier path-sensitive
across all calls.

### What would break

Library authors lose early errors for uncalled, unannotated recursion.
Someone who checked a library today might discover the problem only in
a client. Add a complete signature or contract where independent totality
matters. For genuinely partial operations use a refined argument type or
a public `requires` clause. Adding a type signature can strengthen the
promise, so blindly copying every inferred type is a bad migration.

I would have `types` distinguish an inferred shape awaiting specialization
from a checked promise. This matters particularly because exports default
to public. Checking only private functions on demand would give an export
list the surprising power to change the termination check, and miss most
of the opportunity in modules with implicit exports.

A second, separate language decision would remove the dependence on
`guardRisk`. Let unannotated functions carry their bodies to callers,
including across module boundaries. Inferred conditions can help proofs
and diagnostics, but only **explicit** public contracts would become
independent guarantees clients can rely on without the body. Under this
rule both unused `bad` examples pass, and both calls fail. Both forms of
`divide` are templates. Neither publishes a private predicate. Clients
must still respect opaque types and visibility when proving uses. Reject
explicit contracts that mention private names.

This changes the current public interface and the `PrivateGuard` test.
If a library must be usable without its source or checked body, require
explicit promises for that interface. For example, `divide n m requires
m > 0` suffices but is stronger than necessary. A public condition
`n <= 2 || m > 0` preserves the safe calls in this example. Both compilers
accepted both headers in the original `divide` module. Keep local
inference for helpers like `first` and `pick` in
[types and requirements](../surface-language.md#types-and-requirements).

## Keeping the language as it is

The best place for a new representation is **between inference and
specialization**. [IR](../self-host/IR.surface) already gives verification
first-order calls, branch-local facts, explicit claims and measures.
Going all the way to ordinary Core would lose the difference between
an inadmissible division and a defined Core operation. Keep that IR and
the separation between descent, fuel and cost.

1. **Resolve a binding group once.** Extend the existing indexed tree with
   resolved local slots and global identities, group membership, ordered
   capture lists and dependencies including headers. Keep occurrence IDs
   for the inferred requirements. Today [Inference](../self-host/Inference.surface)
   and [Link](../self-host/Link.surface) both compute top-level strongly
   connected components. Local groups are computed again in specialization,
   which also walks bodies to find captures. First carry the top-level
   groups through `Inferred`, retaining source order separately for checks.
   I tried this change. All 16 replies matched byte for byte, including
   the self-build and 11 rejections. It saved 1.2–1.4% on the small
   requests that built or checked successfully and 0.12% on the self-build.
   It removes a redundant pass, with little impact on total work.
   Add local slots only if they remove the corresponding walks and lookups.
2. **Record why each proof exists.** When constructing bindings, distinguish
   an ordinary definition, method, Boolean law and equation explicitly.
   Carry the defining module, source position and evidence available to
   each one. Derive an ordered list of proof requests, initially including
   every current heuristic decision. `Promises` can then execute requests
   without rediscovering their meaning from `@law.`, `@impl.` and the
   original parsed items. The source dependency graph determines possible
   references. Only specialization knows which callback gets invoked.
3. **Represent the evidence directly.** A provider proving its own laws
   needs its actual methods. A client may see only an opaque operation
   or use a previously proved equation. Encode these choices in the
   proof request and use distinct constructors for abstract operations.
   Today [Calls](../self-host/Calls.surface) and
   [Symbolic](../self-host/Symbolic.surface) coordinate via numeric
   prefixes such as `0:2` and `0:4`. Never make a law available to
   justify itself. Retain negative cases for circular mapping, hidden
   representations and wrong payloads.
4. **Measure repetition before sharing proofs.** Count specializations
   per root and distinct instance keys. Start by sharing closed bodies
   modulo register renaming. Include static arguments, capture layout,
   evidence and visibility in the key. Keep caller assumptions, fresh
   unknowns, recursive hypotheses and verification results local. Sharing
   a success by function name would be unsound. For small programs,
   separately try building a checked Prelude into the compiler. Reuse it
   only for the exact shipped source and primitive environment, with the
   same compiler and checking limits. Fall back to ordinary checking on
   changed input. A host-supplied flag saying “already checked” is
   insufficient.

## Other possible cuts

* **Require structural recursion everywhere.** This could retire real
  machinery for arithmetic ranks and split recursion. It would also
  move counters, explicit stacks and fuel proofs into parsers and
  traversals. The compiler itself uses `decreasing` in `InferTypes.solve`
  and `Symbolic.poly`. Try lowering to a smaller recursion representation
  internally before requiring every author to do it by hand.
* **Forbid branches returning functions.** This simplifies
  [joining captures](../self-host/Emit.surface) but leaves partial
  application, callback specialization and closure growth checks intact.
  It breaks `GuardedChoice` and `StagedClauses` in the
  [typed suite](../test/cli/Typed.hs). I would keep them.
* **Drop laws or interfaces.** This would simplify proof models and
  inference substantially. It would also remove the justification for
  generic rewrites and change the library design. Moving laws to an
  optional import would still require implementing the feature. First
  measure reuse of a checked Prelude.

## Recommended sequence

First give each proof request an explicit reason and a defining binding.
Make a test compare the requested roots with today's decisions, including
the two `bad` examples. Then change just the recursion rule in both
compilers and make `types` tell authors which functions still need a
caller. Turn the two `spin` clients above into permanent tests. Require
the typed suite with reviewed changes in acceptance,
the example streams including resumed states, and a fresh stage 2/3
fixed point before adopting it. Decide public inferred contracts separately.

## Measurement notes

The inputs were the working tree during the CLI parity work. Each compiler
variant was built by the same saved self-hosted compiler and run on the
same unmodified input bundles. Builds used version 2 with all siblings in
`examples/surface` or `self-host` and the shipped libraries. Standalone
checks used version 3 with one source and the libraries, except for the
two-file Prelude control. The measurement switch occupied the incoming
compiler state in scratch copies of `BuildMain`.

For the phase table, return success immediately after `loadModules`,
`link`, `verifyModules`, or verification of the specialized program,
then compare with the complete run. For the Prelude control in the
normal bundle, skip its rows in `verifyAll` while retaining the proof
environments. The laws-and-methods experiment selected just the
`@law.` and `@impl.` rows. The step-only experiment skipped
`verifyModules` entirely. All variants retained inference and linking.

The [temporary runner used for self-builds](self-hosting.md#core-self-build)
counted one dispatch per executed instruction, including branch tests and
result moves, with shared loop bodies and intrinsic arithmetic. The baseline
self-build reply matched the unmodified compiler's 1,052,780 records
byte for byte. Counts are rounded independently. The runner and switches
are outside the repository. These comparisons cover selected programs,
not a soundness proof or a bootstrap of the proposed language.
