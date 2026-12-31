# Self-hosting Telomare

## How the CLI gets its compiler

The [Haskell seed](../self-host/seed/Seed.hs) trusts one fixed entry point,
[BuildMain](../self-host/BuildMain.tel), and its dependencies. During
the Cabal build it parses those sources, resolves names, erases types
and contracts, and specializes the definitions reachable from `step`.
[BundledCompiler](../self-host/bootstrap/BundledCompiler.hs) embeds the
resulting first-order [image](../runtime/hs/Runtime/Image.hs).

The Cabal build alone gives no assurance that the compiler sources type
check or terminate. Run the [rebuild test](../self-host/README.md) when
changing the compiler or seed. The embedded compiler checks the source
bundle as it builds the first native stage. The Haskell type checker,
descent analysis, prover and proof cache live in the private `reference`
component used by tests.

The seed only needs the language subset used to implement BuildMain.
For example, the reachable Prelude implementations are closed bundles of
operations. Giving each method a fixed slot within its defining module
lets parent methods use the same bundle without inferring conversions.
A compiler change that uses parameterized implementations or generated
layers may require extending the seed. Applications can use all features
supported by BuildMain.

At runtime the host supplies the entry module, its siblings and the
bundled library as one request. BuildMain performs all the steps from
parsing through x86-64 emission. The host validates the reply, packages
ELF objects and invokes a C compiler to link the runtime.

The CLI and public Haskell library depend on the portable runtime and
the embedded image. Only the bootstrap splice and reference tests can
import the private seed library. The splice exports image bytes and a table of
[compilation units](#incremental-compilation-units). All commands
send source to the compiler implemented in Telomare. `check`, `compile`,
`build` and `stream` also accept `--compiler PATH` to run a trusted native
compiler. Protocol errors and child failures stop the command.

[Pipeline](../self-host/Pipeline.tel) verifies module obligations and any
step before answering [queries](../self-host/Queries.tel). Tests have
their own verified entry points. [Schema](../self-host/Schema.tel) walks
only the reachable wire declarations and respects constructor visibility.
[FrontReply](../self-host/FrontReply.hs) decodes first-order programs for
IR inspection, tests, terminal sessions and Haskell bindings. The host
validates register scope and calls before preparing the portable image.
See the [protocol](../self-host/README.md#bundle-protocol) and
[cache policy](store.md#bundle-cache).

### Cost of the switch

Keeping the seed for incremental checks would leave two compilers
deciding which programs pass. The host caches successful bundle replies
and [dependency checks](store.md#dependency-groups). The self-hosted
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

## What counts as success?

Freeze one source bundle. Use the embedded compiler to build an executable
from it, then use that executable to compile the same bundle and repeat
once more. With a fixed linker and runtime all three executables should
be byte-identical. Rebuild a modified source tree and check that a changed
diagnostic reaches the running compiler. A fixed point alone could still
reproduce a compiler bug. Exercise positive and negative sources against
an independent reference as well.

## Definition graph experiment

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

### Incremental compilation units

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

### Reusing inference and verification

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

The original cache stored two checked dependency groups. In the 101-test
experiment above, both groups and 100 test images were reused. Three
edits took a median of 3.56 seconds with that cache and 7.29 seconds
without it. A fresh store took 8.39 seconds. But editing one local
dependency invalidated the entire local group, even on a branch that
could supply no evidence to the edited module.

### Module environments

[CheckModules](../self-host/CheckModules.tel) plans imports in the
loader's dependency order. Each plan retains the direct imports with
their positions for scope merging and [wave scheduling](#checking-in-waves).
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

### Independent module verification

[ProofRoots](../self-host/ProofRoots.tel) selects declarations before
linking. A module with no independent obligations skips verification
entirely. Otherwise the same plan now selects the full inferred modules
for each transitive import. [Promises](../self-host/Promises.tel) links
these with the module under test, builds its witness models and applies
the usual visibility rules for opaque types. No sibling can supply a
definition, equation or witness. The driver still links the complete
bundle for queries and the specialized entry check.

The [query checks](../self-host/BuildCheck.hs) replay both kinds of
module unit across a diamond. Changing a data declaration on one branch
invalidates just that branch and the entry. Changing a shared ancestor's
body while preserving its scheme lets every client reuse inference.
Every client with independent obligations must verify again, and a
previously valid law fails. Each reply must match a fresh compilation.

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

### Reusing individual proofs

One proof unit covers all passes of [verification](../self-host/Verify.tel).
Its first-order program already includes assumptions, obligations and
the bodies of reachable specialized instances. The key also contains the
initial facts and verification mode. The result can
include a rank assignment. The compiler retains responsibility for
rebuilding a specialization after an unsuccessful check.
Any rebuilt program must match its own verifier key.

The [query regression](../self-host/BuildCheck.hs) illustrates why source
size makes a poor limit for specialization. Twelve helpers each apply
the previous one twice. The resulting 4,096 increments fold to a constant.
With the old allowance of eight units per source character, adding a
comment containing 8,192 letters in an unimported file turned a work
limit into success. Counting only loaded tokens and decoded strings
fixed that case, but adding an unused function returning a string of
1,100 characters to the entry still changed the result.

[Work](../self-host/Work.tel) still limits each specialization walk
to 524,288 steps. A trial with 131,072 steps ran out during specialization
of the compiler itself. Even a chain of helpers that only duplicates
applications of the identity hits the current limit at sixteen doublings.
This limit can reject large expansions that previously relied on a large
source tree.

The same limit on verification rejected a valid postcondition on the
sum of sixteen independent indicators. Each path is short, but there
are 65,536 paths. The [native regression](../self-host/BuildCheck.hs)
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
still take exponential time. The Haskell seed's prover still follows
every path.

[Ranks](../self-host/Ranks.tel) lists the possible ranks of each
instance followed by an end marker. Taking or skipping a candidate
consumes the same list node. A marker requires exactly one choice
for that instance. If a complete outer assignment leaves an inner
cycle unproved, the search can backtrack to any previous choice.
There is no total visit count to mistake for an unsatisfiable group.
This search can also take exponential time. The host's resource limits
and the separate heuristics for arithmetic and list coverage still apply.

[Emit](../self-host/Emit.tel) folds products of constants, so dividing by
`65536 * 65536` needs no proof. It stops at the largest immediate numeral.
Without that limit, fourteen repeated squarings in the source ran the
compiler out of memory.

Once the program is certified, [codeWork](../self-host/Verify.tel)
counts its statements, headers and returns to bound portable emission
and native simplification. It includes both arms of each choice and
proof bodies inspected by the register scan. Only queries that traverse
the source graph or schema still use the combined token and string
count of the loaded modules.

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

### Reusing specialization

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

### Sharing the executable entry

The entry is already a linked target. Starting the same dependency walk
at `step` captures both its definition and its callees. This gives
`check`, `build`, `compile` and `stream` a common specialization key.
The entry still passes through verification, including retries, after
the compiler checks all independent obligations.

In a local run the chain above had thirteen helpers after `add0` and
a single entry returning `add13 1` with unchanged state. With Prelude
already cached, checking the entry took 5.08 seconds. Appending an
unused identity function took 2.78 seconds and reused the specialization
and verification. Changing `add0` rebuilt both in 4.90 seconds.

[CompilerCache](../self-host/CompilerCache.hs) also stores successful
replies to complete requests. The binary tree key includes the emission
mode and every source file. A paired build and a single native compile
have separate replies. Symbol naming, linking, input and resumed state
are host operations outside this boundary. The request index points to
a content-addressed reply so edits that produce identical code need only
a new index entry.

### Reusing native control flow

[Machine.translate](../self-host/Machine.tel) takes a scheduled body,
its ordered registers, the labels of its recursive group and the next
free resume label. It produces a value expression or control transfer
and any new resume blocks. Only the outer call for each body crosses
the cache boundary. The translation can serve step code and forecasts.
A bundle miss still repeats grouping, liveness analysis, scheduling,
frame construction and sharing. Register renumbering and positions on
surviving calls can cause conservative misses.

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

### Reusing native routines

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

## The module front end

[FrontMain.tel](../self-host/FrontMain.tel) implements the path
from a [source bundle](../self-host/README.md#bundle-protocol) to
verified first-order code. It shares the lexer and expression parser
with the single-file bootstrap. It has its own module, inference,
specialization and verification passes. [BuildMain](../self-host/BuildMain.tel)
takes the same verified program through [native lowering](#native-loop-sharing).

| Boundary | What the next pass can rely on |
| --- | --- |
| [Bundle](../self-host/Bundle.tel) | Located declarations in dependency order. The implicit Prelude is a source module. Siblings, library files and the entry have distinct roles. |
| [Bindings](../self-host/Bindings.tel) and [Index](../self-host/Index.tel) | Grouped clauses, lexical dependencies and a separate identity for each expression occurrence. A refinement attaches to an occurrence even when other uses have the same source position. |
| [CheckModules](../self-host/CheckModules.tel) | Public and private scopes, generalized types, data descriptions, checked method signatures, expanded implementation laws and outstanding proof obligations. Bindings retain declaration order and the dependency groups used for inference. Modules, and the groups inside each, are checked in [waves](#checking-in-waves). |
| [Link](../self-host/Link.tel) and [ProofRoots](../self-host/ProofRoots.tel) | Resolved targets and an ordered list of independent proof requests per module. Each request identifies a binding, its inferred type and the reason for the check. |
| [Specialize](../self-host/Specialize.tel) | Static applications resolved to operations. A recursive closure is keyed by its code and capture layout. Its runtime fields become distinct parameters. All instances known so far are expanded at once, and the new ones they call form the next wave. |
| [IR](../self-host/IR.tel) | First-order registers, calls and branches. Assertions, assumptions, measures and impossible matches still inhabit the exact control flow that reaches them. |
| [Promises](../self-host/Promises.tel), [Goals](../self-host/Goals.tel) and [Verify](../self-host/Verify.tel) | Independent declaration checks and a consistent order for each recursive group. The opaque `Certified` value binds the accepted specialization to its orders, including calls inside proof-only expressions. |
| [Output](../self-host/Output.tel) | A prefix stream with distinct registers and literals, a return for each block and the chosen rank information for each instance. |

### Independent proofs

Inference records requirements at expression occurrences. A proof request
chooses a declaration to check on arbitrary inputs. Many occurrence
requirements can be discharged in the same proof, and a helper without
its own request can still be checked through its callers.

The module checker records the origin of Boolean laws, client equations,
provider equations and method bodies while it has the source declarations.
Before linking, `ProofRoots` also selects signatures, headers and strict
constants. Linking distinguishes nullary cycles. A declaration needs just
one request. A signed recursive function gets a signature check. An
ordinary recursive helper gets checked through its callers. A nullary
cycle still needs checking on entry to the store. The driver checks the
specialized `step` separately.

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
`1 < n` when `0 < t`. The [query tests](../self-host/BuildCheck.hs)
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

### Contracts on callbacks

The structural mapping proof can inspect a recursive map with a result
contract on unrestricted parameters. It uses the clauses for identity
and composition. The independent header check must still prove the
postcondition. In a Boolean length proof, the Haskell reference prover
keeps each arbitrary callback result bound to a fresh symbolic value
when it removes the proof statements from the recursive body.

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

## Executable optimization

Use `telomare ir FILE.tel` to read the verified program and
`telomare optimizations FILE.tel` to see which calls survived simplification.
The numbers after `#` identify the same specializations in both views.
The report counts static call sites across both arms for every entry
target and each target whose count changed inside a function. It also counts
the helpers introduced by sharing before unreachable code is removed.

[Optimize](../self-host/Optimize.tel) takes a certified program and
groups functions by the calls that survive proof erasure. For example,
suppose a list counter `f` calls `g` only in an assertion and `g` calls
`f` on a shorter list. Verification checks their mutual recursion.
The optimizer can turn `f` into an accumulator loop even if the step
also calls `g`. If only the assertion needs `g`, the optimizer skips
it entirely. Merely dropping unreachable functions would miss the
first case.

This separation applies to a fixed specialization. A proof can still
change which functions reach the optimizer. For example, if the only
cycle through `g` uses the assertion, deleting it can let the specializer
inline `g` into the step. The regression gives `g` a recursive call of
its own so both builds exercise the same specialization boundary.

The same edges determine which components the entry needs and which
can run in parallel in [waves](../self-host/Waves.tel). A
component only needs what the compiler has learned about the routines it
calls, and they are all in earlier waves. The waves follow from the call
graph, so the number of workers doesn't affect the result. A singleton publishes a summary of its simplified result
before accumulator conversion, scheduling or batch selection. Mutual
groups consume these facts without assuming anything about peers.
Only the step starts with known boundary sizes. Function parameters
have local register numbers and initially unknown sizes.

[Executable](../self-host/Executable.tel) simplifies a certified block
into `Body Nat`. A binding or decision names a register, and a decision
returns one value to its suffix. Proof statements have no constructor
in this representation. A backwards demand pass drops unused bindings
and decisions. [RuntimeBlock](../self-host/RuntimeBlock.tel) consumes
this representation and produces `Body Site`. Only the latter carries
captures, offers and joins. Each change in evaluation order computes
the live sets for the new order.

[Demand](../self-host/Demand.tel) first analyzes results between local
simplification and loop fusion. It follows projections backwards from their uses.
Each register needs either its whole value or a tree of selected
fields. At this stage tests, arguments and escaping results need the whole operand.
Joining uses across arms produces a single layout for the shared
definition. A pair with one live child becomes that child, so a
projection at the caller can become an alias. The analysis writes the demand next to the
name of each binding, so it can follow the parts of a decision in parallel.

Local simplification already handles a projection of a visible pair.
Demand can also change both exits of a decision or generate a routine
for a previously processed singleton component. Calls with compatible
inputs can reuse a routine for the same selection of fields. The original remains
available to whole-value callers. After dropping unused computations,
every remaining recursive call must be able to use the same layout.
If an update needs a discarded field, or an exit hides a required
constructor, the caller keeps the original layout. To limit duplicated
code, a variant may contain at most 64 bindings and decisions in total,
counting both arms before final alias elimination. Local decisions
do not duplicate a function and have no such cap. See the
[correctness argument](../proofs/native-recursion.md#selecting-result-fields).

When a wrapper returns another call directly, that call needs exactly
the wrapper's requested layout. When the wrapper builds a new pair,
simplification first drops unused fields. A backwards walk then
determines what the remaining computations need from their callees.
For example, selecting the second field of `(snd p,fst p+2)` only
needs the first field of `p`.

The compiler keeps pending requests for function and layout pairs.
It retries a caller after its dependencies enter the cache. Each root
request allows 128 visits including retries and cache hits. An
unsupported dependency or an exhausted budget discards the tentative
definitions and leaves the original call intact. A direct recursive
callback would need a termination argument spanning both the call
chain and each walk over a fresh body. The pending list makes the
work bound explicit and allows sibling requests to share results.

After fusion and result specialization, the compiler chooses one
argument layout per eligible routine. It visits callees first, so a
wrapper that just forwards a parameter can inherit the callee's demand.
This also lets a result variant use fewer input fields than its source.
Unused arguments take zero in their existing slots. A single selected
child goes directly into its slot. Two selected children share a pair.
The existing simplifier removes projections of known pairs, including
the work that computed discarded fields. The decision rewrite can do
the same when a caller builds the argument in different branches.

The analysis starts with no demand on recursive arguments. It adds
fields needed to build the next iteration's arguments until the layout
supplies every read. An unchanged argument in the same slot already
has that layout. Swapping slots can require additional fields. If eight
rounds do not establish coverage, the original arguments stay intact.
Builtins, mutual groups and routines with hidden initializers retain
their input conventions. Their calls to earlier components still use
the selected layouts. The compiler computes the final recurrence facts
after this pass so the step and forecasts share the same executable
body. See [argument layout safety](../proofs/native-recursion.md#selecting-argument-fields).

Selecting argument fields can expose another opportunity to select
result fields. For example, if `use` reads only the first field of
its second argument, the call `use 2 (stats n)` introduces a projection
of `stats n`. The compiler runs result selection on those projections,
including ones in recursive updates once their argument layout is
established. It can then eliminate the work producing the second field
inside `stats`. A whole-value use of the same register still keeps both
fields.

Both passes generate routines. Each component numbers them from a range
of its own and adds them to a private cache in front of the shared one.
After the wave the compiler publishes them for later waves. Two components
in one wave can therefore make the same routine. At the end the compiler
keeps the first of several routines with the same origin and code, redirects
calls to the others, and closes the gaps in the numbering.

New result variants may in turn use fewer input fields. The compiler
visits the components in waves again, since they now include generated
routines, and gives each one a local worklist. When a visit generates routines, it puts those routines ahead
of the requesting caller. Each task records the first fresh ID from
that visit. The generated bodies and the returning caller already use
the layouts of older targets. Applying only changes from that ID onward
prevents projecting an argument twice. The compiler composes successive
selections for callers that have yet to run.

A completed result variant can serve another caller even if it now
takes fewer fields than its source. For example, selecting the first
result of `change k (x,y) = (x+2,y+1)` can leave a routine taking only
`k` and `x`. A later caller with a pair must pass its first field.
The compiler computes this selection relative to the source's current
arguments, skipping projections already performed. Equal layouts allow
a direct call. If the source lacks a required field, the compiler
tries a new specialization.

Each component and the entry block pay for their own worklist.
Start with 128 units plus one per binding or decision in the caller,
up to 256 units total. Charge one per visit, including retries that
only adapt calls. This bounds repeated scans even for very large
callers. The earlier 128-request limit for resolving dependencies of
one result selection still applies independently.

Charge each new definition for its size and for the portion of that
size that remains after crediting eliminated bindings. For instance,
a 20-binding variant of a 25-binding source costs 35 units, while the
same size variant of a 40-binding source costs 20. Count both arms
and use the simplified result before further argument narrowing.
This estimates static work removed. It cannot predict which arm runs
or how many times the caller will execute. Reusing an existing routine
adds no definition charge.

Consider calls in the order of the rewrite. Each call spends from the
remaining allowance only when its whole request succeeds, including
all new dependencies. For example, a wrapper may request a helper
before its own cost is known. If the wrapper is too expensive, discard
the provisional helper and its charge. A later call can still select
that helper directly. Definitions already requested successfully in
the same visit remain available. This also makes a cache hit free
even when the last successful request spent all the available credit.

The first pass visits requests in rewrite order. For each newly
generated definition, compare the original and surviving `Invoke`
binding IDs. Redirecting a call to a variant preserves its ID. Only
a missing site counts as an eliminated call. Sum the savings across
new dependencies. Reusing a cached definition earns no further credit.

Give priority to eliminating calls to branching recursive routines.
[Executable](../self-host/Executable.tel) supplies the same test for
fusion and specialization. Add consecutive self-calls, take the larger
count across a decision's arms, then add calls in the shared suffix.
A maximum greater than one signals branching recursion. Two calls in
mutually exclusive arms can still represent a linear loop. An unknown
callee earns ordinary call credit.

When the budget is tight, try to make room for the cheapest missed
request that eliminates a call to a branching routine. If that cannot
be done, try the cheapest missed request that eliminates any call.
In either case lower the ceiling for requests below that priority
and retry the visit at most once under the original total limit.
Compare attempts first by the number of calls removed to branching
routines and then by total calls removed. Keep the first on a tie.

These are static estimates. The test ignores argument sizes and the
frequency of each branch. Requests within each class still compete in
rewrite order. See the [ordering experiment](../bench/native/README.md#prioritizing-call-elimination)
and [competing recursive calls](../bench/native/README.md#competing-recursive-calls).

At the worklist limit, finish pending tasks with result generation
disabled and apply outstanding argument changes. The eight local
checks for recursive arguments still apply separately. See the
[comparison with whole batches](../bench/native/README.md#choosing-specializations-individually).

[ValueFacts](../self-host/ValueFacts.tel) keeps canonical operands,
known pairs and a short list of reusable projections and arithmetic
expressions. Six recent expressions bound search and retention.
A call clears that list. Division stays separate so a projection can
still select the single-result primitive. Arms inherit the enclosing
facts. Only a choice between existing operands records its alternatives
in the continuation. Distributing a node count requires both
alternatives to have known sizes. This removes the traversal in
[SelectedTree](../bench/native/SelectedTree.tel).
[Subtree](../bench/native/Subtree.tel) selects an unknown projection
on one path and keeps the walk.

[Recurrence](../self-host/Recurrence.tel) describes an iteration
before scheduling. It records the tested parameter, cutoff, base,
recursive arm, individual decreases, result registers, tail positions,
invariant parameters and other calls. The result analysis can use
these registers directly. Only the forecast assigns a debit price to
an edge. Mutual groups use ordinary lowering.

For example, try this program with the two inspection commands.

```haskell
score [] = 7
score (_:xs) = score xs + 3
step (_, (s,i)) =
  let xs = map (\x -> (x,x)) (forest i)
  in (s,(length xs,score xs))
```

The map preserves the spine. The unit count traverses the input
directly, and the score becomes seven plus three times that count.
If the mapped value also escapes, the producer stays live. The same rules
apply inside a recursive caller. A test such as `null xs` can inspect
the original spine even when the mapping function branches. A unit
count of an append can count its inputs separately and add the results.
We split one level per original count to bound code growth on shared
expressions. Reusing a unit count requires it to precede its consumers.

A subset of unary right folds also acquires a
hidden accumulator. The caller still supplies one argument. The loop
initializes the new slot from the base literal and the compiler
analyzes the transformed body again before scheduling it.

### Fusing maps, zips, filters, prefixes and left folds

```haskell
step ((_,n),(s,i)) = (s,sum (map (\x -> n + length (forest x)) (forest i)))
```

[Fusion](../self-host/Fusion.tel) recognizes the element calculation
and the left fold after simplification. In this example `sum` supplies
a seed of zero and adds each mapped value to the accumulator. The
generated loop takes the map's arguments and the seed. It advances
one input link at a time without allocating the mapped list.
`telomare optimizations` identifies both source functions and the new
loop. Sites using the same producer, consumer and input position share the loop.

A producer can also advance two lists together. This dot product
stops as soon as either list is empty.

```haskell
step (_, (s,i)) =
  let product x y = length (forest x) * length (forest y)
  in (s,sum (zipWith product (forest s) (forest i)))
```

A fold over `zip` that reads both fields with `fst` and `snd` has
the same cost. After fusion the simplifier can see both the pair
constructor and the projections. It removes the constructor if no
other use remains. Returning pairs from a filter keeps them intact.

The compiler recognizes the two empty tests and the two immediate
tails in the recursive call. Each input can absorb a single-use map,
even after the zip has fused with its consumer. This version of the
dot product has the same cost as the first.

```haskell
step (_, (s,i)) =
  let sizes xs = map (\x -> length (forest x)) xs
  in (s,sum (zipWith (\x y -> x*y) (sizes (forest s)) (sizes (forest i))))
```

A nested zip can supply an input too. The combined traversal stops
when any input ends. A single map result passed to both inputs stays
shared.

Each cursor can also filter its own input. For example, with state
`[2,5,1,4]` and input `[1,2,3,4,5,6,7,8]`, this returns `[(5,4),(4,5)]`.

```haskell
step (_, (s,i)) =
  let a = filter (\x -> 2 < length (forest x)) (forest s)
      b = filter (\x -> 3 < length (forest x)) (forest i)
  in (s,zip a b)
```

Rejecting 2 advances only the state cursor. Once 5 passes, it waits
while the other cursor skips 1, 2 and 3. A filter on the completed
pair advances both cursors on rejection.

Each input can run its own pipeline of maps, filters and prefixes.
In this example the first `take` counts accepted elements. The second
counts raw elements, so only 4 passes the second filter. On the same
state and input the result is `[(5,4)]`.

```haskell
step (_, (s,i)) =
  let sizes xs = map (\x -> length (forest x)) xs
      a = take 2 (filter (\x -> 2 < x) (sizes (forest s)))
      b = filter (\x -> 3 < x) (take 4 (sizes (forest i)))
  in (s,zip a b)
```

A hidden argument counts how many input pipelines are ready for the
current row. A waiting cursor can supply its original head directly.
If the pipeline computed a new value, the loop carries that value
across retries in another argument. This avoids repeating callbacks
or consuming the last element of a prefix twice. The last pipeline
never needs to save its value.

A nested zip feeding a filter on one side of an outer zip stays
separate because retrying that filter would need to advance a group
of inputs together.

A stage can skip the element, produce one element, update one
accumulator or return the final answer. For example, this pipeline runs in a single traversal.

```haskell
step (_, (s,i)) =
  let sizes = map (\x -> length (forest x)) (forest i)
      small = filter (\x -> x < 7) sizes
      big = filter (\x -> 2 < x) small
  in (s,foldl (\a y -> a*2+y) 3 big)
```

A rejected element skips all subsequent tests and updates. If every
element is rejected, the fold returns its seed. When the output is a
list, only accepted elements need a continuation frame. A count such
as `length (filter p xs)` adds one per accepted element. The same
rule supports a literal seed and a fixed positive increment.

A prefix stage can end the whole traversal. `takeWhile` stops at
the first failed test. Each `take` counts the elements that reach it.
For example, this program returns `[3,4]` on `[1,2,3,4,5,6,7,8]`.

```haskell
step (_, (s,i)) =
  let sizes = map (\x -> length (forest x)) (forest i)
  in (s,take 2 (filter (\x -> 2 < x) sizes))
```

Reversing the last two stages to `filter (\x -> 2 < x) (take 2 sizes)`
returns the empty list on that input. Both numbers reach `take` before
the filter discards them. At the start of each iteration the loop
checks all remaining `take` counts. Even an upstream filter stops immediately
when a downstream count reaches zero.

A slice can also skip an initial prefix. On the same input, the
following program sums 3, 4 and 5. It skips the first two element
calculations and stops before the sixth.

```haskell
step (_, (s,i)) =
  let sizes = map (\x -> length (forest x)) (forest i)
  in (s,sum (take 3 (drop 2 sizes)))
```

`drop` counts only elements reaching its stage. A preceding filter
still needs to evaluate its predicate to decide which elements count.
`dropWhile` tests up to and including the first failure. It passes that
element and every subsequent one to the next stage. Each `dropWhile`
has a private flag, so two predicates can stop at different positions.
Two calls that already return shared suffixes stay separate when
fusion would copy the retained list.

The compiler follows register uses back from consumers to producers.
For example, specialization emits the two maps below before either sum.
Both sums can use the same generated loop, each with its own input.

```haskell
step (_, (s,i)) =
  let sizes xs = map (\x -> length (forest x)) xs
      a = sizes (forest s)
      b = sizes (forest i)
      c = sum a
      d = sum b
  in (s,(c,d))
```

Fusion replaces the call at the consumer's position. A capture
computed between a map and a fold is available there. If only one
arm of a decision consumes a map, the other arm can skip it entirely.
The surviving operations keep their order. A checked `head` uses
the same rule, even when several checks precede the projection.

Independent left folds over the same list can share a traversal.
Here the compiler groups three folds. Their combined loop is the
only consumer of `ys`, so the map can fuse into it. Each forest
length is computed once.

```haskell
step (_, (s,i)) =
  let ys = map (\x -> length (forest x)) (forest i)
      a = sum ys
      b = product ys
      c = foldl (\acc x -> acc*2+x) 3 ys
  in (s,(a,b,c))
```

The loop carries each accumulator in a separate argument. It builds
the result tuple once at exhaustion. For an empty input it returns
`(0,1,3)`. A proved count such as `length` on a filtered input can
join the group with a fixed seed and increment.

If the caller combines the answers, the loop can return the combined
value directly. For example, changing the final line above to
`in (s,(a+b)*c)` makes the loop add and multiply its final accumulators
once. The caller receives the number without allocating a three-field
tuple. For `in (s,((a,b),c))` the loop builds just the requested shape.
The same rule applies to searches after resolving any missing answers.

The compiler follows uses across unrelated bindings. The calculation
must use only literals, group answers and its own earlier results.
Only its final value may be needed afterwards. A decision ends the
scan, and calls stay in the caller. For example, if one branch still
needs `a` and another needs `b`, the tuple keeps both available.
The compiler uses a separate loop for a custom result expression,
which can increase code size. All calls still return one value.

Within a straight sequence of bindings, the compiler keeps one open
group per input. An unrelated computation can supply a later seed.
Reading any result closes that group before the read, so a fold seeded
by `b` starts a new group. Decisions close all groups. Each arm and
the continuation can form their own groups.

Removing the intermediate list requires a single remaining use after
grouping. Returning the list alongside the results keeps it available
even when the folds combine. An update may branch, call other functions
and capture invariant parameters. Reading the remaining list or
changing another parameter prevents recognition as a left fold.

Searches such as `any`, `all` and `find` stop on the first decisive
element. For example, this program visits only the first three input
links on `[1,2,3,4,5,6,7,8]`.

```haskell
step (_, (s,i)) =
  let sizes = map (\x -> length (forest x)) (forest i)
  in (s,headMaybe (filter (\y -> 2 < y) sizes))
```

The Prelude expresses `headMaybe` as a search with an always-true
predicate. The former `uncons` implementation exposed both the head
and tail to the optimizer even though the caller wanted only the
head. Checked `head` uses a first projection. The compiler still
requires proof that the list is nonempty. A search that changes
another parameter on the recursive call or returns the remaining
tail keeps its original traversal.

An independent search can join a group that already needs the whole
input. For example, the following program computes each forest length
once. On the same input, `any` tests only the first three lengths and
`sum` uses all eight. The result is `(36,True)`.

```haskell
step (_, (s,i)) =
  let ys = map (\x -> length (forest x)) (forest i)
  in (s,(sum ys,any (\x -> 2 < x) ys))
```

Each search saves its first answer and skips its predicate on later
elements. A miss evaluates the original default at exhaustion, even
when that default calls another function. A fold seeded by a search
result must wait for that search to finish.

When every consumer is a search, the loop stops as soon as all of
them have answered. On the same input the first `find` below succeeds
at 2. Only the second predicate runs on 3, 4 and 5. The loop returns
`(Just 2,Just 5)` without mapping the last three elements.

```haskell
step (_, (s,i)) =
  let ys = map (\x -> length (forest x)) (forest i)
  in (s,(find (\x -> 1 < x) ys,find (\x -> 4 < x) ys))
```

A composed map can still run its elements in parallel. Forking them
requires one input and one result per element. To keep independent
work available to workers, the compiler keeps such a map separate
from a zip, filter or fold when the element computation directly calls a function with multiple
self-calls on one control-flow path. The decision appears in
`telomare optimizations`. This is a static estimate. Small inputs can
pay extra allocation and dispatch costs even with a single worker.
For standalone searches, groups containing only searches and bounded
prefixes the compiler favors early exit even for branching callbacks.
This avoids starting expensive work on a suffix that may never be
needed. A late match can lose the benefit of parallel execution.

Rebuild the compiler and regenerate steps, forecasts and instruction
budgets together. The portable inspection format, public call arity,
checkpoint encoding and host ABI are unchanged.

## Native loop sharing

[Machine](../self-host/Machine.tel) lowers a verified program to a
[native plan](../self-host/MachineCode.tel). Calls and resumes become
jumps or returns in [x86-64](../self-host/X86.tel). Ranks justify
termination during checking. The loop itself does no rank computation.
See the [nested recursion argument](../proofs/termination.md#bounded-nested-recursion)
for the treatment of inner resets.

[Sharing](../self-host/Sharing.tel) extracts repeated conditional
expressions from that plan. It runs once before the choice of native
execution, cost or span. This keeps the verifier's view of inlined
functions intact and charges the generated calls in both forecasts.
The pass compares decisions with at least 20 bindings and tests. It
uses arm sizes to shortlist matches, then checks the entire expression
up to a consistent renaming of at most two free input slots. A single
surviving occurrence stays inline. Delaying this choice until after
proof preserves the caller facts needed by the
[positive divisor example](../bench/native/README.md#where-automatic-sharing-could-help). It can skip a match to limit
search work. Only these comparisons go through the functions in order.
Collecting the decisions of a function doesn't depend on the others. Neither
does rewriting it, because the comparisons fix the numbers of all extracted
functions first. Both are maps. See the [measurements](../bench/native/README.md#integrated-native-sharing)
and the [slot argument](../proofs/native-recursion.md#shared-conditional-expressions).

The native path follows projections through known pairs before the
backward liveness pass. This lets it drop the boundary tuple when
`step` immediately destructures it. A pair that escapes still gets built.

The step and all recursive groups keep their parameters in fixed frame
slots. The plan writes a call from another function as `Enter key args`.
The emitter evaluates each argument straight into the slot where the
callee expects it. A transfer within the group updates the slots in
parallel. The emitter skips unchanged slots and assigns up to four
remaining moves to RAX, RCX, RDX and R8. All reads precede all writes,
so argument permutations require no special handling. Larger transfers
and operands that can call helpers use temporary frame slots visible to
the collector. No value held only in a temporary register crosses a call.

Mutual entry points share one body. The frame reserves enough argument
slots for the widest member and clears any unused ones on a jump.
Multiple labels require a dispatch tag. A group that can suspend also
has a slot for the address where its frames begin. A single-label loop
needs neither.

At each suspension the [backward pass](../self-host/RuntimeBlock.tel)
already knows which registers the suffix reads. Remove the result
register and save the remainder in register order. A branch with a
shared suffix saves it once before entering either arm. The fields and
then the resume tag go on a [separate stack](../proofs/native-recursion.md#the-continuation-stack)
of 64-bit words, one per worker. The resume block knows how many fields
to pop into local slots. Consecutive frames with the same tag and only
zero fields share one word that counts them. For example, a numeric countdown
that adds a constant on return can save an empty frame. Any number of pending additions
takes one word. See the [liveness argument](../proofs/native-recursion.md#fixed-frames-and-parallel-assignment).

Generated code pushes and pops without calling the runtime. The rare
cases, a full stack and a frame of zeros, are placed after the code that
jumps to them. The session holds the top of the stack at byte 72 and its
end at 80. The collector scans the stack of the job that collects.

Walking the plan's
definitions backwards from the entry discards unreachable code and
gives every caller a smaller index than its callees. Two references to
one recursive group therefore share its loop.

The [emitter](../self-host/X86.tel) works in four passes over one
function.

1. Compile the plan to a tree of fragments. They name slots and the
   targets of branches but have no sizes. An expression leaves its value in
   RAX, or in the flags if it is a comparison.
2. Walk the tree backwards for liveness. This finds which slots the code still
   needs when a helper can collect, and drops each write to a slot that
   nothing reads later. The two arms of a branch have separate root sets.
   Their union determines what must survive the predicate.
3. Walk forwards and assign physical slots, which fixes the size of every
   instruction. The first 16 slots of a frame take a one-byte offset.
4. Write the bytes from right to left, when the end of every branch is known.

The third pass keeps the group parameters in
place and reuses dead local slots. A local takes its slot after its
right-hand side finishes, so the last use of the previous value can
occur in that expression. Temporary operands go above the surviving
values. The same layout determines frame offsets and bits in the
collector's root maps. Calls with identical maps in one function share
a site number.

Code that rarely runs, such as the slow path of an addition, does not sit
next to the code that usually does. Any fragment can escape to its rare
part, which the last pass places after the usual code of the whole function
and which jumps back when it is done. The common case thus
falls through without taking a branch.

Two arms that each take at least 256 KB are assembled at the same time. The
sizes already fix where each one ends. The left arm numbers its root maps
from zero, and a [final pass](../proofs/native-recursion.md#roots-in-an-active-frame)
from right to left replaces these numbers and joins the text. The result is
the same as from a single walk.

The layout records the header width so parameter accesses can use
their original offsets directly. For each new local the emitter gathers
the surviving non-header slots. If they occupy a consecutive prefix,
the local goes immediately after it. Otherwise the emitter counts the
slots in the lower half of the candidate range and searches only the
half containing the first gap. This [linear search for a vacancy](../proofs/native-recursion.md#roots-in-an-active-frame)
preserves the previous slot choices without constructing a second tree
of occupied slots at each binding.

The [host adapter](../self-host/NativeReply.hs) decodes the
[reply](../self-host/README.md#bundle-protocol), expands each mask to
the frame width and uses the same ELF writer and C runtime as the built-in
backend. The emitter places simple operands directly in argument
registers. Within straight code it remembers whether RAX or the flags still
hold the value it stored last. There is
[no global register allocator](#a-register-convention-for-generated-code).

[NativeCost](../self-host/NativeCost.tel) translates that same plan
into an executable recurrence for the [native meter and cell bounds](execution.md#forecasting-a-native-step).
See the [termination and accounting argument](../proofs/native-recursion.md)
for its invariants and limitations. To pick up changes to BuildMain,
rebuild the CLI and recompile the application. Recalculate native
budgets for the new executable.

[ForecastDemand](../self-host/ForecastDemand.tel) walks a framed step
backwards after sharing. It distinguishes three uses of a local. The
forecast may need only its charges, its exact value, or a value whose
cells may survive in the successor. A single set of live slots would
conflate the last two uses. For example, an input that selects a branch
must be read exactly, but the [next reserve](../proofs/native-recursion.md#carrying-a-reserve-across-records)
can drop its cells if neither arm stores them.

Each forecast selects the expression it will price. The walk follows
that expression's operands and combines both arms' demands before
visiting a shared definition. Time and peak then walk the selected
expressions forwards, assigning one slot to each binding and projecting
the value from a report only where needed. Span uses the same boundary
retention information and keeps its full schedule of events.

[NativeEquation](../self-host/NativeEquation.tel) prices the recursive edges and
checks the scheduled body for the required frame layout. Both the predictor and the termination checker use
[Descent](../self-host/Descent.tel) to identify projections and constant
decrements. The predictor keeps the side of each projection to distinguish a
[list traversal from a full tree walk](../proofs/native-recursion.md#structural-recursion).
After sharing, it checks for added calls and resolves
[nested calls](../proofs/native-recursion.md#nested-calls) in dependency
order. A summary records the measure and extra parameters needed to
predict one call. [NativeTime](../self-host/NativeTime.tel) can use
an equation at one call site and the ordinary
recurrence at another, even for calls to the same function.
See the [accounting argument](../proofs/native-recursion.md#countdown-equations)
and [instruction forecast example](execution.md#predicting-instruction-debits).

All three forecasts share the [constant increment rule](../proofs/native-recursion.md#constant-increments).
NativeEquation records how each call advances and where it adds to
the count. A numeric countdown or a right-spine walk can carry an
accumulator or add on return. These choices are independent. For
example, `length` and its tail-recursive version use the same traversal
and both run without continuation frames after accumulator conversion.

[NativeRange](../self-host/NativeRange.tel) computes the exact sum,
charges transfers and resumes, and counts the additions and predecessors
reaching each limb threshold. The caller can
use the value inside a map or as the next record's state. NativeTime
can still use the cheaper visit equation when it discards the result.
NativePeak and NativeSpan use the same schedule, each selecting the
fields it needs from the summary.

The previous length shortcut required an immediate final sum. Reusing
that guard for span would miss a two-link list with an accumulator
starting at `2^63-1`. Counting every link as a numeric decrement would
also overcharge a list like `(1,9223372036854775811)`. Its first tail
projection shares the entire numeral. The summary uses the full length
for additions and resumes, and the numeric suffix for predecessors.

For [SumList](../examples/surface/SumList.tel) the increment depends
on the head. Writing `foldl extendTree emptyTree (forest i)` gives
the same kind of loop. NativeEquation records a [carried sum](../proofs/native-recursion.md#summing-list-heads)
with just the cursor position. Each visit takes the right projection
and adds the head before the tail call. NativeRange computes
each ordinary sum once and tracks the last two result widths for
serial space. A numeric suffix leaves the value unchanged, so the
predictor can price all its additions together. The numeric seed
guard and operand order matter because `extendTree` can build
ordinary pairs when its left operand is a tree.

For `foldr (flip extendTree) emptyTree (forest i)`, the recursive
result takes the left operand position. NativeEquation checks that
the only register saved across the call is the head. It accepts
either an immediate base literal or an unchanged seed parameter.
NativeRange saves the ordinary heads, prices the numeric suffix at
the seed's width, then processes those heads in reverse order.
The [stack calculation](../proofs/native-recursion.md#summing-on-return)
counts the words on the target's stack, two for a nonzero head and one
for a run of zeros.

[NativePeak](../self-host/NativePeak.tel) reuses the countdown equation
and rolling window for binary sums. The compiler measures each
continuation before lowering, while the set of saved registers is
explicit. Its [serial reserve](../proofs/native-recursion.md#serial-peak-space)
charges one pending frame per level to the stack and only the sums to the
arena. A second pair of window slots computes
the actual value so later bindings can use it. The step sums retained
cells and reuses temporary space across serial calls. For
[additive tail loops](../proofs/native-recursion.md#additive-tail-loops),
the compiler checks the accumulator update before multiplying one
iteration's cost by the trip count.

An [exact summary](../proofs/native-recursion.md#summaries-inside-the-recurrence)
replaces its callee at the original routine key. The ordinary
recurrence for that routine gets a private key for guard failures.
This lets a recursive caller or a map callback use the summary
without requiring a formula for the caller itself. The recurrence
combines retained and temporary bounds just as the step entry does. Both
routines keep a list as their argument, since the predictor's own calls
pass one. The plan marks such inputs `Listed` where the program's
routines have `Arguments`.

[NativeSpan](../self-host/NativeSpan.tel) shares the binary sum check
and rolling window with NativePeak. For a scheduled
pair with known captures it also counts the limbs allocated by every
addition, including repeated subtrees. It replaces the call's trace
with its work, span, fork count and maximum nesting depth. The
[trace interpreter](../proofs/native-recursion.md#work-and-span) combines
these with the surrounding forks. A map needs no special rule for
callbacks that use a summary.

For [repeated schedules](../proofs/native-recursion.md#repeating-a-closed-schedule),
NativeSpan uses the same additive loop check as NativePeak. It runs the
loop's ordinary forecast with a count of one to capture the schedule
after lowering. The same call supplies the increment and the first
iteration's allocation. Further samples cover changes in the width
of the accumulator. The [FibBatches benchmark](../bench/native/README.md#predicting-repeated-batches)
shows the effect of increasing the trip count.

For [bounded arithmetic loops](../proofs/native-recursion.md#bounded-arithmetic-loops),
a call feeding only the output can use a cheaper peak summary.
[NativeRange](../self-host/NativeRange.tel) checks the lowered loop,
where a projected remainder and a division that constructs a pair are
distinct operations. It derives an accumulator bound and generates a
guard over the initial arguments for all intermediate values.

Both arms of a [decision](../proofs/native-recursion.md#conditional-reports)
see the same outer slots. Only the selected arm supplies a report to
the shared continuation. The ordinary cost interpreter can handle
individual expressions inside either arm. For [structural counts](../proofs/native-recursion.md#space-for-structural-counts)
the compiler checks the returned sum and saved registers in addition
to the visit schedule. This distinguishes an empty list continuation
from a tree continuation holding a pending sibling.

For a [weighted tree count](../proofs/native-recursion.md#reusing-a-boundary-size),
[Machine](../self-host/Machine.tel) passes the derived weights to the entry
block. Alongside copy and projection forwarding, [ValueFacts](../self-host/ValueFacts.tel)
tracks the sizes of constructed pairs. [TreeSize](../self-host/TreeSize.tel)
uses three coefficients per known size, so repeated sharing never expands
into a tree of duplicated expressions. Each arm inherits the outer facts.

A known size takes at most two products and two sums to scale and evaluate.
The compiler reserves two sets of four temporary register numbers per assignment above
the highest original binder in either arm. If the scan exhausts its fuel,
lowering skips the optimization. Backwards liveness removes pairs used
only by the fold and retains those returned as state. Replacing calls before
fork pairing also removes both halves of any scheduling event that would
have involved the fold. The ordinary function remains available elsewhere.

For a remaining tree count, [NativeTree](../self-host/NativeTree.tel) generates
one traversal shared by the span and memory predictors. Each pending
subtree carries its fork depth and the height of its incoming stack.
These can differ even on paths of the same length because runs of zero
frames share a word. A numeric subtree contributes its entire chain at
once. The span predictor uses height for the critical path and fork
depth. Both report the highest stack on any path.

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

### Active frame size and collection

In the [two-list regression](../self-host/BuildCheck.hs), only the head of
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

### Inline arithmetic

The [emitter](../self-host/X86.tel) keeps both operands in the helper's
argument registers. For addition, monus, multiplication, less than and
numeric equality it tests whether both values fit in 63 bits. A tagged
operand goes directly to the existing helper. When both inputs fit,
the generated instructions compute the result in RAX. A sum with bit
63 set or a signed multiply overflow takes the same fallback with the
original operands. A subtraction that borrows returns zero. The
[allocation rules](../proofs/native-recursion.md#the-native-recurrence)
and instruction meter stay unchanged for these operations.

For `x == 0`, `0 == x` and `0 < x` with a literal zero, the native
emitter tests the entire value with `TEST`. A comparison leaves its answer
in the flags, and the branch that consumes it uses them directly. It
only becomes a number, with `SETcc` and `MOVZX`, if something else reads
it. Only zero has an empty right spine. An
ordinary pair and a wide numeral always have nonzero representations.
This keeps a list match constant time even when the program tests each
successive tail. Comparing the lengths of every suffix would take
quadratic time.

The second projection of an immediate numeral is its predecessor, so
`SUB` and `ADC` compute it in place. Only a wide numeral calls the
runtime. A pair whose first field is a literal zero and whose second is
an immediate numeral is the successor, computed with `LEA`. Every other pair
calls `nl_x64_cons`. Its common path is 11 instructions that take the next
cell of a free run, whose address stays in R13. We kept that call out of
line since the compiler contains many construction sites.

The emitter tracks two facts about a value. It can be a small numeral or
even a single bit. The result of a comparison is a bit. Subtracting from a
value or dividing it keeps these facts. Such an operand needs no test of its
tag, and the product of two bits is an `AND`. The facts hold for a slot from
its binding on and need no analysis. When both fields of one pair are read
together, they share a single test of its tag.

For `/` and `%`, the verifier still checks the positive divisor and
sees the full division followed by a projection. When the projection
is the pair's last use, the [native plan](../self-host/Machine.tel)
requests just the quotient or remainder. The emitter uses unsigned
`DIV` on two immediate operands with a nonzero divisor. Tagged operands
and raw zero divisors use the runtime's single-result helpers. The
[forecast](../self-host/NativeCost.tel) charges only the selected
result's limbs. A live pair keeps the full operation.

The emitter shares one hardware division when adjacent bindings request
opposite results from the same frame slots or small literals. This works
in either order, including before a tail transfer. For example,
`let d = n+1 in (x / d,x % d)` uses one `DIV` on immediate inputs.
Writing `n+1` twice introduces a second addition between the divisions.
The emitter leaves such expressions alone. It also keeps the original
two helper calls for tagged inputs and raw zero divisors. See the
[benchmark](../bench/native/README.md#sharing-quotient-and-remainder)
and [allocation argument](../proofs/native-recursion.md#the-native-recurrence).

The plan uses a separate `DivPart` constructor because the runtime's
quotient and remainder opcodes 6 and 7 already name portable library
functions in `Use`. Keeping the projection check in its own function
also matters for self-hosting. Matching the layout, operation and whole
suffix in one nested pattern inside the recursive translator failed to
finish a self-build in four minutes. With the smaller match the same
compiler built the next stage in about 40 seconds.

### A register convention for generated code

Generated routines used to follow the C calling convention. Every call went
through `nl_x86_call`, every routine saved registers and tested the status
of each call, every helper wrote its result to memory and every argument
list was a chain of heap cells. The profile of the compiler compiling itself
was flat. The cost was in the volume of instructions, which missed the
instruction cache, and not in any one helper.

The code now has a [convention of its own](../self-host/README.md#bundle-protocol).
Calls between routines are direct and take no prologue, helpers return in
RAX, and refusals [drop the native stack](../proofs/native-recursion.md#records-of-pending-calls).
A routine needs no test after a call. The runtime's entry points hold the
bridge to C in one place. It also made each later step a local change to the emitter.

These are successive versions of the code generator, all compiling the same
sources of BuildMain. The [benchmark notes](../bench/native/README.md#a-register-convention)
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
`Enter` as `List Code`. The seed's checker accepts recursion through a nested
list only if the fold is written in place, so the constructor holds a spine
of `Fan` instead. And NativeTime's walk over the plan ended in a wildcard
that treated unknown forms as reading nothing. When `Enter` arrived, the walk
dropped the argument of a solved Fibonacci call and the forecast was 3 for
every input. The walk now lists its leaves, and anything else is an error.

### Scheduling independent calls

For [ordered list reductions](../bench/native/README.md#what-the-compiler-chooses),
the choice happens earlier, while the implementation argument is still
available. [Pipeline](../self-host/Pipeline.tel) tries the split schedule
first and retains the ordinary definition as a fallback if verification
fails. Each candidate gets fresh specialization and proof results.

The shape of this fallback matters to the compiler itself. Two explicit
branches that each called the verifier and emitter grew the compiler's
native code from 29,590,464 to 37,790,386 bytes in a local build.
Iterating over the candidates with one recursive function and emitting
once produced 29,580,840 bytes. The compiler inlines nonrecursive
helpers, so giving a repeated expression a local name can still leave
two copies of its code.

[RuntimeBlock](../self-host/RuntimeBlock.tel) pairs adjacent live
calls inside a straight-line block. It slices backwards from the second
call's arguments through any intervening assignments. A slice that needs
the first result rules out the pair. Otherwise its producers move before
the first call and the pass rebuilds liveness for the new order. It stops
at branches and existing pairs. The portable path keeps its old order.
The two arms of a choice and the code after it need nothing from each other,
so the pass schedules all three at once.

[Machine](../self-host/Machine.tel) emits a fork before the first
call, a choice between a joined result and the ordinary second call,
and a marker at the common continuation. The parent still evaluates the
second call's arguments or saves its continuation. In a worker the host
copies the arguments to the first slots of the frame, exactly where a
direct call puts them. A detached recursive call starts with an empty stack.
This keeps both continuations and the observable state on the parent.

A fork only records whether its second call is a detached transfer to
the same recursive group. The debit clock needs no other hint. It turns
the oldest waiting fork into a task, so a loop that offers one call per
iteration can hand out all of them, and no credits are divided up front.

The [emitter](../self-host/X86.tel) accepts up to 16 arguments on
each side, all resident slots or immediate numerals. Internal transfers
in multi-member groups and unsupported operands stay serial. The session
ABI holds the job count at byte 60 and the joined value at 64. At a fork,
generated code copies the target and arguments to a record on the session's
fork stack without a call. At the join it drops the record, or calls the
runtime if the fork became a task. A session that runs alone has no room for
records and skips both. Bytes 96 and 104 hold the current level and the
level of the top record. Bytes 112 and 120 delimit the free records.

**The debit clock.** The credit counter at byte 32 holds only the credits
left until the next beat. The check that every loop already makes then
calls the runtime, which refills the counter.
A beat turns the oldest record of the current task into a new task. Only
the oldest 16,384 forks of a task are recorded. Each task counts its own
debits, whether it runs on a stolen thread or in place at its join, so the
set of tasks does not depend on timing.

[Bulk](../self-host/Bulk.tel) recognizes a second form of independence
after specialization and verification. In a single-function recursive
group it looks for the empty-list case and a single recursive call on
the tail with unchanged parameters. The remaining computation must build
one result from the head and invariant parameters and prepend it to the
recursive result. A second recursive call, a use of the tail in the
element computation or a changing accumulator rules this out. Simple
expressions without a non-builtin call keep the ordinary lowering.

The native plan gives the element computation its own framed routine.
The map stays an ordinary recursive function. It forks that routine for the
head, calls itself on the tail, then joins and prepends the result. Any
element can thus become a task, and a long one doesn't delay the others.
RuntimeBlock may already have paired the call on the tail with the first call
of the element. It then moved the operands of that call in front of both.
Bulk returns them to the start of the element's routine.
Each element keeps a frame on the continuation stack until the walk reaches
the end of the list. All forecasts treat the map like any other recursion.

The compiler relies on this wherever items don't depend on each other. It
first computes what the items share, such as size summaries or function
numbers, then maps over them, and only then looks for the first error or
adds up offsets. Promises, proofs of recursive groups, native plans and
function emission all have this form. The specializer can't know the
instances in advance, so it maps over one wave at a time. Each body numbers
its registers and callees on its own. The specializer then gives new callees
their final numbers in the order in which they were found, and a last map
renames the bodies.

A task hands out one waiting fork per beat. So a map can run at most about
`1 + d/4000` elements at once if each costs `d` debits, however many threads
there are. Scanning or rewriting a function costs less than a beat on
average. The passes from lowering to emission therefore map over groups of 32
functions, with `mapGroups` in [Work](../self-host/Work.tel).

Lowering treats the entry as one more function, the last one. One walk of
each finished function collects its callees and offers and counts its
expression leaves. X86 finds the reachable functions from these summaries.
It fixes function numbers in dependency order, groups bodies by that
size estimate, and maps one assembler over them with a shared immutable
numbering table. Each invocation produces its own code, relocations and
root maps. Restoring number order before serialization makes emitted bytes
independent of grouping and scheduling.

### Checking in waves

A module only needs the ones it imports, and a dependency group only needs
the groups whose names it uses. [Waves](../self-host/Waves.tel) sorts such
rows by the length of their longest chain of dependencies. Rows of the same
length can't need each other, so one map checks them all. Both
[CheckModules](../self-host/CheckModules.tel) and
[Inference](../self-host/Inference.tel) use it.

Each top-level group has a type store of its own. This is enough because a
finished group publishes closed schemes, and its obligations only mention its
own types and the shapes of declared data. Groups inside a `let` still share
the store of the definition around them, since they can use the types of its
parameters.

Errors are the ones a serial walk would report. If a row fails, only rows
before it can still fail with an earlier error, and everything they need
comes before them too. So the remaining waves keep just those rows. All names
of a module are in scope from the start. A warning that a pattern variable
hides a definition therefore no longer depends on which was checked first.

Each task collects its own cells while the others keep running. This
needs no write barrier because no cell ever changes, so a cell only refers
to older ones. Threads claim memory in blocks, and joining a task takes
over its blocks. A task marks from its own frames and the arguments of its
unjoined tasks, and stops at cells that belong to an ancestor. A task that
finishes with more than one block marks from its result alone and moves the
live cells together, because it may wait a long time for its join. Nobody
else refers to those cells. No other cell ever moves. Marks also
survive from one collection to the next, so a cell that stays live is
usually traced once. The [memory argument](../proofs/native-recursion.md#shared-arena)
explains why both are safe. A heap is due for collection once it has as
many unmarked cells as the arena has unclaimed, and at least a block of
them. If a task still runs out
of space, it waits while the others collect, including those that wait for
a join. If that frees too little, the caller keeps the results of finished
tasks, drops the other tasks and takes the serial edges already emitted for
their calls. It drops the results too if it runs out again.

At most `P` threads run at once. A thread that waits for a running task
gives up its place to a spare thread. A task that nobody has started runs
in place on the thread that needs it. There is no estimate of a task's
size. The beat bounds the cost of making tasks instead, since each one
follows 4,000 debits of work.

[NativeSpan](../self-host/NativeSpan.tel) interprets the same
markers on the serial path. This measures available parallelism before
runtime admission. See the [invariants](../proofs/native-recursion.md#independent-calls)
and [execution options](execution.md#automatic-parallelism-within-a-record).

### Reproducing the native self-build

Run the [rebuild script and differential tests](../self-host/README.md)
from a checkout on x86-64 Linux. Record the linker, runtime and compiler
sources alongside the results. Re-run these checks for changes to the
source protocol, verifier, native plan, emitter or runtime.
