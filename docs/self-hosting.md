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
import the private seed library. The splice exports bytes. All commands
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
deciding which programs pass. The host instead caches successful bundle
replies. A change anywhere in the bundle requires another check. The
compiler can eventually expose finer dependencies without teaching the
host how to resolve names or verify proofs.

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
| [CheckModules](../self-host/CheckModules.tel) | Public and private scopes, generalized types, data descriptions, checked method signatures, expanded implementation laws and outstanding proof obligations. Bindings retain declaration order and the dependency groups used for inference. |
| [Link](../self-host/Link.tel) and [ProofRoots](../self-host/ProofRoots.tel) | Resolved targets and an ordered list of independent proof requests per module. Each request identifies a binding, its inferred type and the reason for the check. |
| [Specialize](../self-host/Specialize.tel) | Static applications resolved to operations. A recursive closure is keyed by its code and capture layout. Its runtime fields become distinct parameters. A work list visits each new instance. |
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
search work. See the [measurements](../bench/native/README.md#integrated-native-sharing)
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
has a stack slot. A single-label loop needs neither.

At each suspension the [backward pass](../self-host/RuntimeBlock.tel)
already knows which registers the suffix reads. Remove the result
register and save the remainder in register order. A branch with a
shared suffix saves it once before entering either arm. The stack
holds the resume tag, those fields and the previous stack in a single
spine. The resume block knows how many fields to pop into local slots.
For example, `length` only needs the returned count to add one. Its
sole resume tag is zero. Thousands of pending additions therefore fit
in one immediate numeral. See the [liveness argument](../proofs/native-recursion.md#fixed-frames-and-parallel-assignment).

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
charges transfers and resumes, and counts the additions, predecessors
and stack operations reaching each limb threshold. The caller can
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
counts the target's two links per frame even though the predictor
stores just one head per ordinary link.

[NativePeak](../self-host/NativePeak.tel) reuses the countdown equation
and rolling window for binary sums. The compiler measures each
continuation before lowering, while the set of saved registers is
explicit. Its [serial reserve](../proofs/native-recursion.md#serial-peak-space)
charges one pending frame per level. The cumulative bound charges both
pushes at every internal node. A second pair of window slots computes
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
subtree carries its fork depth and the live cell count of its incoming
stack. These can differ even on paths of the same length because some
frames compress. A numeric subtree contributes its entire chain at
once. The span predictor uses height for the critical path and fork
depth. The memory predictor uses the largest live stack on any path
for the serial reserve. Both use the same cumulative allocation.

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

[Machine](../self-host/Machine.tel) emits an offer before the first
call, a choice between the stolen result and the ordinary second call,
and a marker at the common continuation. The parent still builds the
second argument tuple or saves the second continuation. In a worker,
the reserved entry word `UINT64_MAX` selects arguments copied directly
to fixed slots. A detached recursive call starts with an empty stack.
This keeps both continuations and the observable state on the parent.

The [emitter](../self-host/X86.tel) accepts up to 16 arguments on
each side, all resident slots or immediate numerals. Internal transfers
in multi-member groups and unsupported operands stay serial. An offer
with target zero still balances the join. The session ABI adds an enable
flag at byte 56, the job count at 60 and the joined value at 64. With
one worker the generated code skips both runtime calls.

[Bulk](../self-host/Bulk.tel) recognizes a second form of independence
after specialization and verification. In a single-function recursive
group it looks for the empty-list case and a single recursive call on
the tail with unchanged parameters. The remaining computation must build
one result from the head and invariant parameters and prepend it to the
recursive result. A second recursive call, a use of the tail in the
element computation or a changing accumulator rules this out. Simple
expressions without a non-builtin call keep the ordinary lowering.

The native plan gives the element computation its own framed routine.
The map reverses the input spine and works through four heads at a time.
It offers three calls, evaluates one locally, then joins in reverse offer
order and prepends all four results. Leftovers run individually. The
group width bounds temporary storage independently of list length. Both
cost forecasts see this same loop, including the reverse pass, argument
tuples, local calls and output spine.

The compiler uses this optimization for its own function emission.
During the reachability walk X86 counts expression leaves per body.
It fixes function numbers in dependency order, groups bodies by that
size estimate, and maps one assembler over them with a shared immutable
numbering table. Each invocation produces its own code, relocations and
root maps. Restoring number order before serialization makes emitted bytes
independent of grouping and scheduling.

The caller's outstanding offers also identify when collection is safe.
Each worker joins its descendants before publishing a result. When the
caller has no pending offers, its existing frame maps and the original
boundary suffice to trace the record. The sweep returns holes and unused
region tails to the free list. Workers can then claim new ranges of up
to 128 adjacent cells. A collection before the first offer also pins
the original boundary so a long serial prefix can precede parallel work.

The runtime stops offering work when one eighth of the free space at
the start of the interval remains. At the next request for a range
with no pending offers, it collects. With tasks outstanding,
it keeps half that margin in reserve for the serial allocation check.
On pressure the owner can drain pending work and take the serial edges
already emitted for the corresponding calls.

Each worker keeps a bounded table indexed by target. Short steals and
withdrawals cause exponentially longer gaps between samples of the same
target. The caller also checks the space claimed by the last outer pair.
For a map, the first offer carries the other heads. When the caller has
no outstanding work it can probe their combined size and collect before
the batch, or decline all three offers for an oversized group. The probe
assumes 48 allocation cells per ordinary input pair and inspects at most
one pair per four cells claimed since collection. These estimates only
affect scheduling. Recovery still handles underestimates.

[NativeSpan](../self-host/NativeSpan.tel) interprets the same
markers on the serial path. This measures available parallelism before
runtime admission. See the [invariants](../proofs/native-recursion.md#independent-calls)
and [execution options](execution.md#automatic-parallelism-within-a-record).

### Reproducing the native self-build

Run the [rebuild script and differential tests](../self-host/README.md)
from a checkout on x86-64 Linux. Record the linker, runtime and compiler
sources alongside the results. Re-run these checks for changes to the
source protocol, verifier, native plan, emitter or runtime.
