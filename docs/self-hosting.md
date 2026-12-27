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
specialized function names. All commands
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

### Reusing inference and verification

A computational ID omits the very facts on which a proof can depend.
For example, changing `keep x requires x > 1` to `keep x requires x > 2`
leaves the body `keep x = x` intact. A test calling `keep 2` must now fail
verification. The [CLI regression](../test/cli/Main.hs) checks this with
a warm store and with caching disabled.

[Pipeline](../self-host/Pipeline.tel) separates the leading shipped
modules, remaining dependencies and entry module. Each dependency group
runs [inferWith](../self-host/CheckModules.tel) with a continuation that
links the current prefix, verifies the new declarations and returns their
inferred representations. Later modules cannot supply proof evidence to
earlier groups. A failed dependency proof can now appear before a type
error in the client. The dependency work budget is based on token counts
and string sizes across the prefix, so changing a client cannot raise or
lower an import's budget.

The [host](../self-host/CompilerCache.hs) memoizes those applications
in the embedded interpreter. The bootstrap function table selects calls
by name. A rename can lose reuse. The key uses the image digest, instance
number and exact tree arguments, including captured values. Static parts
of the continuation are compiled into the instance. The host publishes
misses only after a successful enclosing reply. A native compiler executes
the same checks directly.

With dependency caching enabled, the same 101-test experiment took a
median of 3.56 seconds across three edits, compared with 7.29 seconds
without the store. Both dependency groups and 100 test images were
reused. A fresh store took 8.39 seconds. For CountTests, changing the
imported `tally` reused just the shipped group and took 2.63 seconds
versus 5.56 seconds uncached. These are local measurements. The cost
of serializing inferred modules can outweigh reuse for cheap checks.

### Reusing individual proofs

The unit of reuse is a call to [verifyPasses](../self-host/Verify.tel).
Its first-order program already includes assumptions, obligations and
the bodies of reachable specialized instances. The key also contains the
initial facts, verification mode and actual work budget. The result can
include a rank assignment. The compiler retains responsibility for
rebuilding a specialization after an unsuccessful check.
Any rebuilt program must match its own verifier key.

[Runtime.Image](../runtime/hs/Runtime/Image.hs) walks the call graph
backwards from the selected instances. Only their callers need to
participate in nested lookups. The verifier itself runs in the ordinary
interpreter, including its retries of failed groups. A hit for an enclosing
group skips its entire computation. Misses are available locally before
publication, so repeated proof inputs within a request share work.

The exact source-size budget made unrelated edits change every proof
key. [ClosedPromise](../self-host/ClosedPromise.tel) rounds specialization
and verification budgets up to a multiple of 65,536 for independent
proofs and the executable entry in both cached and uncached runs.
This can allow a proof near the former resource limit to complete.
Native emission, test image generation and application execution retain
their original limits.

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
capturing the root, arguments, writer, proof mode, budget and retry
targets. A hit recovers the program together with its retry index.
Names, source positions and expression indices still affect reuse.
Initially even appending a comment to CountTests missed all three
specializations because the exact budget changed. Rounding it as above
reused all three. Keeping only the relevant requirements also let an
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
| [Promises](../self-host/Promises.tel) and [Verify](../self-host/Verify.tel) | Independent declaration checks and a consistent order for each recursive group. The opaque `Certified` value binds the accepted specialization to its orders, including calls inside proof-only expressions. |
| [Output](../self-host/Output.tel) | A prefix stream with distinct registers and literals, a return for each block and the chosen rank information for each instance. |

### Independent proofs

Inference records requirements at expression occurrences. A proof request
chooses a declaration to check on arbitrary inputs. Many occurrence
requirements can be discharged in the same proof, and a helper without
its own request can still be checked through its callers.

The module checker records the origin of Boolean laws, client equations,
provider equations and method bodies while it has the source declarations.
After linking, `ProofRoots` selects the other requests from signatures,
headers, strict constants and nullary cycles. A declaration needs just
one request. A signed recursive function gets a signature check. An
ordinary recursive helper gets checked through its callers. A nullary
cycle still needs checking on entry to the store. The driver checks the
specialized `step` separately.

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
and collects up to two free input slots. It can skip a match to limit
search work. Only these comparisons go through the functions in order.
Collecting the decisions of a function doesn't depend on the others. Neither
does rewriting it, because the comparisons fix the numbers of all extracted
functions first. Both are maps. See the [measurements](../bench/native/README.md#integrated-native-sharing)
and the [slot argument](../proofs/native-recursion.md#shared-conditional-expressions).

The native path follows projections through known pairs before the
backward liveness pass. This lets it drop the boundary tuple when
`step` immediately destructures it. A pair that escapes still gets built.

The step and all recursive groups keep their parameters in fixed frame
slots. A call from another function still passes an argument list, which
the callee unpacks once. A transfer within the group updates the slots in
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
zero fields share one word that counts them. For example, `length` only
needs the returned count to add one. Any number of pending additions
takes one word. See the [liveness argument](../proofs/native-recursion.md#fixed-frames-and-parallel-assignment).

Generated code pushes and pops without calling the runtime. The rare
cases, a full stack and a frame of zeros, are placed after the code that
jumps to them. The session holds the top of the stack at byte 72 and its
end at 80. The collector scans the stack of the job that collects.

Walking the plan's
definitions backwards from the entry discards unreachable code and
gives every caller a smaller index than its callees. Two references to
one recursive group therefore share its loop.

The [emitter](../self-host/X86.tel) uses RAX for expression results.
It records frame reads, writes, helper calls and control flow in a tree
of fragments with known byte lengths. A second liveness pass walks this
tree backwards. It computes which slots the caller still needs when a
helper can collect. The two arms of a branch have separate root sets.
Their union determines what must survive the predicate.

When flattening the tree, the emitter keeps the group parameters in
place and reuses dead local slots. A local takes its slot after its
right-hand side finishes, so the last use of the previous value can
occur in that expression. Temporary operands go above the surviving
values. The same layout determines frame offsets and bits in the
collector's root maps. Calls with identical maps in one function share
a site number. All offsets and site numbers have fixed widths, so this
pass preserves the branch distances computed earlier.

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
registers. Allocation is local to an operation or a transfer. There is
no global register allocator.

[NativeCost](../self-host/NativeCost.tel) translates that same plan
into an executable recurrence for the [native meter and cell bounds](execution.md#forecasting-a-native-step).
See the [termination and accounting argument](../proofs/native-recursion.md)
for its invariants and limitations. To pick up changes to BuildMain,
rebuild the CLI and recompile the application. Recalculate native
budgets for the new executable.

[NativeEquation](../self-host/NativeEquation.tel) extracts equations from the
live register body while recursive calls and their continuations are
still explicit. Both the predictor and the termination checker use
[Descent](../self-host/Descent.tel) to identify projections and constant
decrements. The predictor keeps the side of each projection to distinguish a
[list traversal from a full tree walk](../proofs/native-recursion.md#structural-recursion).
After sharing, it checks for added calls and resolves
[nested calls](../proofs/native-recursion.md#nested-calls) in dependency
order. A summary records the measure and extra parameters needed to
predict one call. [NativeTime](../self-host/NativeTime.tel) walks the
step backwards, keeping values needed for state, control and later
predictions. It can use an equation at one call site and the ordinary
recurrence at another, even for calls to the same function.
See the [accounting argument](../proofs/native-recursion.md#countdown-equations)
and [instruction forecast example](execution.md#predicting-instruction-debits).

All three forecasts share the [constant increment rule](../proofs/native-recursion.md#constant-increments).
NativeEquation records how each call advances and where it adds to
the count. A numeric countdown or a right-spine walk can carry an
accumulator or add on return. These choices are independent. For
example, `length` and its tail-recursive version use the same traversal
and produce the same value, but only the first pushes empty frames.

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
without requiring a formula for the caller itself. The caller pays
for the argument tuple on both paths. The recurrence combines
retained and temporary bounds just as the step entry does.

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
the step analysis first walks backwards to mark uses that need exact
values. A call feeding only the output can use a cheaper summary.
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

For a tree count, [NativeTree](../self-host/NativeTree.tel) generates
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
emitter tests the entire value with `TEST`, then produces a Boolean
with `SETcc` and `MOVZX`. Only zero has an empty right spine. An
ordinary pair and a wide numeral always have nonzero representations.
This keeps a list match constant time even when the program tests each
successive tail. Comparing the lengths of every suffix would take
quadratic time.

The second projection of an immediate numeral is its predecessor, so
`SUB` and `ADC` compute it in place. Only a wide numeral calls the
runtime. A pair whose first field is a literal zero and whose second is
an immediate numeral is the successor, computed with `LEA`. Every other pair
calls `nl_x86_cons`, whose common path takes a cell without building any
collector state. We kept that call out of line since the compiler
contains many construction sites.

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

### Scheduling independent calls

[RuntimeBlock](../self-host/RuntimeBlock.tel) pairs adjacent live
calls inside a straight-line block. It slices backwards from the second
call's arguments through any intervening assignments. A slice that needs
the first result rules out the pair. Otherwise its producers move before
the first call and the pass rebuilds liveness for the new order. It stops
at branches and existing pairs. The portable path keeps its old order.
The facts known before a choice are all that its arms and the code after it
need, so the pass lowers all three at once.

[Machine](../self-host/Machine.tel) emits a fork before the first
call, a choice between a joined result and the ordinary second call,
and a marker at the common continuation. The parent still builds the
second argument tuple or saves the second continuation. In a worker,
the reserved entry word `UINT64_MAX` selects arguments copied directly
to fixed slots. A detached recursive call starts with an empty stack.
This keeps both continuations and the observable state on the parent.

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
calls the runtime through the pointer at 128, which refills the counter.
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
