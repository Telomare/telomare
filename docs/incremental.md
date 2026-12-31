# Incremental compilation

[Using the store](store.md) · [Compiler](compiler.md) ·
[Measurements](history.md#incremental-compilation)

`--store DIR` keeps two kinds of results. The **reply** to a whole request can
be reused with any compiler. **Units** of a request that missed can be reused
only with the embedded compiler, because the host has to interpret it to see
them.

A native compiler gains nothing from units. It checks a small program in 0.07
seconds and the compiler's own sources in 4.3. With the embedded one, a
one-line change to those sources takes 224 seconds with a warm store and 259
without one. Units help where no native compiler can run.

## Units

[CompilationUnit](../self-host/CompilationUnit.tel) defines six functions.
Each applies a supplied function to its input. The call site chooses how
much work a hit skips and which data that work can see.

| Unit | Input and captured context | Reusable result |
| --- | --- | --- |
| `moduleInference` | Module identity, origin, entry flag, declarations, work allowance and imported environment | Inferred scopes, indexed bodies and obligations |
| `moduleVerification` | Inferred module, ordered proof roots and full transitive imports | Independent verification outcome for this module |
| `specializationUnit` | Reachable targets and the request for a proof or entry | Specialized program and retry index |
| `proofUnit` | Program, initial facts and verification mode | Verification outcome including ranks |
| `nativeBody` | Scheduled body, registers, group labels and first free label | Control flow and new resume blocks |
| `nativeRoutine` | Routine and the symbol assignments it reads | Machine code, frame size, relocations and root masks |

The native compiler inlines these applications. When producing the
embedded image, the [seed](../self-host/seed/Seed.hs) keeps a separate
instance for each specialized application function. It records the unit
kind against each instance number and fails the build if a kind is missing.
Previously the host looked up recursive helpers by name. Replacing a
recursive helper with a library fold could inline the whole cache boundary.
Now the assembler and specializer can both use `mapFromList`.

The [host](../self-host/CompilerCache.hs) keys a unit by the image digest,
instance number and exact arguments. The instance fixes the static parts
of the supplied function. Dynamic captures become arguments. For example,
changing a definition in Prelude can invalidate a law in an unchanged
local module because verification captures its imports. The unit
kind labels statistics. It would be insufficient to identify either
the computation or its inputs.

[Runtime.Image](../runtime/hs/Runtime/Image.hs) follows incoming calls
from the unit table. Only callers that can reach another unit need to
run through the memoizing interpreter. A module verification hit skips
its nested specializations and proofs. On a proof miss,
the verifier runs its internal retries in the ordinary interpreter.
Misses are available for reuse within the request and reach disk only
after a successful enclosing reply.

## Inference and verification

A computational ID omits the very facts on which a proof can depend.
For example, changing `keep x requires x > 1` to `keep x requires x > 2`
leaves the body `keep x = x` intact. A test calling `keep 2` must now fail
verification. The [CLI regression](../test/cli/Main.hs) checks this with
a warm store and with caching disabled.

[Pipeline](../self-host/Pipeline.tel) preserves three boundaries for
diagnostics. It checks the leading shipped modules, the remaining
dependencies and then the entry. Within each section inference finishes
before verification. A failed dependency proof therefore precedes a type
error in the entry. Neither phase caches a whole section. Inference sizes
its work from each module's own tokens and decoded strings. The linked
world contains definitions and values. It carries no work budget.

## Module environments

[CheckModules](../self-host/CheckModules.tel) plans imports in the
loader's dependency order. Each plan retains the direct imports with
their positions for scope merging and [wave scheduling](compiler.md#checking-in-waves).
It also lists each transitive origin once in module name order. Two
paths through a diamond therefore contribute one copy of their shared
ancestor's declarations. Planning the whole graph lets a local module
follow an ancestor through the shipped library.

The inference registry projects each finished module to its public
scope, data descriptions and interface declarations. Direct imports
merge in source order so conflicts still point to the second import.
Prelude supplies the default scope. Transitive descriptions and theories
support inferred types and inherited methods without bringing their names
into scope. The projection conservatively includes all such declarations
from each reachable module, even if the client uses just one.

The inference unit receives this environment and the current module's
own inputs. It cannot see imported function bodies. The
[store checks](../test/cli/Main.hs) change a grandparent interface law
while preserving the method scheme. That edit must still reach inference
to regenerate a provider's obligations.

## Independent module verification

[ProofRoots](../self-host/ProofRoots.tel) selects declarations before
linking. A module with no independent obligations skips verification
entirely. Otherwise the same plan now selects the full inferred modules
for each transitive import. [Promises](../self-host/Promises.tel) links
these with the module under test, builds its witness models and applies
the usual visibility rules for opaque types. No sibling can supply a
definition, equation or witness. The driver still links the complete
bundle for queries and the specialized entry check.

The [query checks](../test/compiler/BuildCheck.hs) replay both kinds of
module unit across a diamond. Changing a data declaration on one branch
invalidates just that branch and the entry. Changing a shared ancestor's
body while preserving its scheme lets every client reuse inference.
Every client with independent obligations must verify again, and a
previously valid law fails. Each reply must match a fresh compilation.

## Proofs

One proof unit covers all passes of [verification](../self-host/Verify.tel).
Its first-order program already includes assumptions, obligations and
the bodies of reachable specialized instances. The key also contains the
initial facts and verification mode. The result can
include a rank assignment. The compiler retains responsibility for
rebuilding a specialization after an unsuccessful check.
Any rebuilt program must match its own verifier key.

## Specialization

The executable term ID omits contracts. Using it to recover a proof
program could hide a strengthened precondition several calls away.
Using the entire linked world would make an unrelated declaration
invalidate every specialization. [ClosedPromise](../self-host/ClosedPromise.tel)
instead builds a small linked world for each independent proof.

The binding traversal collects free names and expression indices from
clauses, patterns and headers. Each reachable definition keeps its own
scope entries, type, recursion flag and inferred requirements for those
indices. The visited map closes cycles. The compiler also supplies the
implicit list and unit constructors. Generated values can refer to
private definitions indirectly, so the compiler uses the full world
when it encounters them or cannot finish collecting dependencies.

The call to `assemble` carries the ordered targets and a continuation
capturing the root, arguments, writer, proof mode and retry
targets. A hit recovers the program together with its retry index.
Names, source positions and expression indices still affect reuse.
Initially even appending a comment to CountTests missed all three
specializations because the exact budget changed. The fixed allowance
preserves all three. Keeping only the relevant requirements also let an
unrelated assertion introduce new obligations without disturbing an
existing proof.

## The entry point

The entry is already a linked target. Starting the same dependency walk
at `step` captures both its definition and its callees. This gives
`check`, `build`, `compile` and `stream` a common specialization key.
The entry still passes through verification, including retries, after
the compiler checks all independent obligations.

[CompilerCache](../self-host/CompilerCache.hs) also stores successful
replies to complete requests. The binary tree key includes the emission
mode and every source file. A paired build and a single native compile
have separate replies. Symbol naming, linking, input and resumed state
are host operations outside this boundary. The request index points to
a content-addressed reply so edits that produce identical code need only
a new index entry.

## Native control flow

[Machine.translate](../self-host/Machine.tel) takes a scheduled body,
its ordered registers, the labels of its recursive group and the next
free resume label. It produces a value expression or control transfer
and any new resume blocks. Only the outer call for each body crosses
the cache boundary. The translation can serve step code and forecasts.
A bundle miss still repeats grouping, liveness analysis, scheduling,
frame construction and sharing. Register renumbering and positions on
surviving calls can cause conservative misses.

## Native routines

Once the backend assigns routine numbers, [assembleRoutine](../self-host/X86.tel) takes a routine and the
sorted list of symbol assignments it can read. This keeps unrelated
symbols and the routine's own output position out of the key. The cached
rows include text, frame size, relocations and root masks. The caller
puts them in the current module order.

Using just the direct call graph would miss an input to the assembler.
An optional parallel offer encodes its worker number when the worker is
available. Offers cannot by themselves keep workers alive. The shared
[traversal](../self-host/MachineCode.tel) ignores offers for reachability
and includes their targets when collecting assembly inputs.
