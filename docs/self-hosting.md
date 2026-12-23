# Self-hosting Telomare

The compiler in [self-host](../self-host/README.md) is written in ordinary
`.tel` modules. It can rebuild its [Core step and predictor](#core-self-build)
from source and [emit its own native object](#reproducing-the-native-self-build).
The CLI uses it by default for native compilation of `.tel` files.
The Haskell compiler remains the bootstrap seed and independent reference.

For everyday use, see [CLI examples, request formats and test commands](../self-host/README.md).
For changes to the compiler, start with the [module front end](#the-module-front-end)
and follow the verified program into [Core](#from-verified-calls-to-core)
or [native code](#native-loop-sharing).

## How the CLI gets its compiler

When Cabal builds the CLI, [BundledCompiler](../app/BundledCompiler.hs)
asks the seed to check `self-host/BuildMain.tel` and embeds its
erased program. GHC tracks the compiler and library sources as build
dependencies. The installed CLI needs no compiler files in the working
directory. A broken BuildMain can now prevent the CLI from building.

[CompilerImage](../app/CompilerImage.hs) resolves local names to slots
at build time and evaluates this private image in the CLI process.
In a local trial, running BuildMain in the seed's test interpreter to
compile `step (_, (s,i)) = (i,s)` took about 43 seconds. A prototype
with resolved slots took about 3 seconds on the same request. Both
times exclude loading the compiler. Embedding the erased program also avoids
building a native first stage on every clean build. BuildMain itself
handles the source bundle, verification, machine plan, forecast and
x86-64 emission. The host packages the reply as ELF and links the runtime.

The main cost for users is compilation time and memory. In one local
run on x86-64 Linux, compiling `step (_, (s,i)) = (s,i)` to an object
took 3.27 seconds with the bundled compiler and 0.12 seconds with
`--seed`. GHC reported 482 MiB and 11 MiB of total memory in use,
respectively. These figures describe the compiler process. The generated
program runs independently of GHC.

Use `compile --seed` for the previous native backend or
[`--compiler PATH`](../self-host/README.md#using-the-cli) to choose
a trusted executable or saved Core compiler. A compiler failure ends
the command. The CLI never retries with another compiler. Saved Core
input, Core and assembly listings, `check`, `build` and `stream` keep
their previous defaults.

## What counts as success?

Freeze a source bundle `S` containing the compiler, its libraries and
the language definitions it needs. Fix the entry module, options and
work limits. Run each build in a fresh process with the store disabled.

| Stage | How to produce it |
| --- | --- |
| 0 | Build today's Haskell compiler from a recorded revision. |
| 1 | Compile the compiler sources with stage 0. |
| 2 | Run the stage 1 Core step on `S`. Save the compiler it emits. |
| 3 | Run the stage 2 Core step on the same `S`. Save its output independently. |

For the **first self-build**, stages 2 and 3 must have the same canonical step
ID. Both must also compile other programs correctly and reject bad ones.
Change a compiler diagnostic in `S`, rebuild with stage 2 and exercise
the changed diagnostic. This checks that the source actually drives the
build. Stage 1 may differ because the seed can lower the same program
differently.

For **build parity**, repeat with the full checked prelude and both emitted
artifacts. Compare the stage 2 and 3 step IDs, predictor IDs, model and
schema. [Core.Content](../src/Core/Content.hs) ignores printer names and
temporary node numbers. [Core.Report](../src/Core/Report.hs) carries the
metadata separately. A stable compiler can still miscompile programs, so
also compare programs against independent results.

The host supplies files and exact boundary sizes, runs the compiler,
validates its reply and writes artifacts. A failed request must reach
the caller without retrying the source with the seed.

## Core self-build

Run the [bundle checks](../self-host/README.md#bundle-checks) from the
repository root. Use a fresh stages directory for each rebuild.

```sh
work=$(mktemp -d)
cabal test build-test --test-options="--rebuild $work/stages" --test-show-details=direct
```

The rebuild checks the step and its digits predictor together. Running the
result in the reference evaluator can take minutes per case. Pass
`--compiler $work/stages/two.core --cases` as the test options to exercise
that path. On x86-64 Linux, compile the saved step to run the same checks
faster.

```sh
telomare compile "$work/stages/two.core" -o "$work/build-main" +RTS -M7G -A128m
cabal test build-test --test-options="--compiler $work/build-main --cases"
```

## The module front end

[FrontMain.tel](../self-host/FrontMain.tel) implements the path
from a [source bundle](../self-host/README.md#bundle-protocol) to
verified first-order code. It shares the lexer and expression parser
with the single-file bootstrap. It has its own module, inference,
specialization and verification passes. [BuildMain](../self-host/BuildMain.tel)
takes the same verified program through [Core emission](#from-verified-calls-to-core)
or [native lowering](#native-loop-sharing).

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

## From verified calls to Core

[BuildMain](../self-host/BuildMain.tel) and
[FrontMain](../self-host/FrontMain.tel) share the
[pipeline](../self-host/Pipeline.tel) through verification. The
inspection stream omits measure code. Reconstructing it from a rank tag
would lose, for example, the projections that bind a pattern variable
in a header. The backend takes the program and selected orders together
at the point where verification succeeds.

| Pass | What it settles |
| --- | --- |
| [RuntimeBlock](../self-host/RuntimeBlock.tel) | Walk backwards from each result, keeping needed definitions. Slice a stated measure separately, including the header bindings it reads. |
| [CallBound](../self-host/CallBound.tel) | Count possible calls along one path. Distinguish suffix walks, disjoint walks over a tree and overlapping calls. |
| [Machine](../self-host/Machine.tel) | Separate calls from returns. Give each pending computation a resume label and save its environment. For Core, turn these transfers into a bounded loop over a label, environment and stack. |
| [MachineCode](../self-host/MachineCode.tel) | Express the resulting program as primitive recursion and references to earlier definitions. Values carry size information for later loop entries. |
| [Assemble](../self-host/Assemble.tel) | Share each distinct machine instruction before expanding it. Emit two roots in one table of ordinary Core terms. |

If a path can call the group at most once, a rank of m admits at most
m+1 invocations. With branching factor b greater than one, a disjoint
tree walk has at most m nonempty parents and at most 1+b·m invocations,
including empty children. Incomparable projection paths justify this
count. Calls in separate arms can use the same path. For branching
without disjoint paths or a sum proof, use b^(m+1). Multiply each
bound by one plus the number of continuation sites, since one invocation
can resume each site at most once. A loop can always stop early.

### Bounded nested recursion

Both the depth and the repeat count in this example are runtime inputs.
The result is `m^n`.

```haskell
repeatN 0 f x = x
repeatN j f x = repeatN (j-1) f (f x)

walk 0 m x = x+1
walk k m x = repeatN m (walk (k-1) m) x
step ((n,m),_) = (walk n m 0,0)
```

Specialization gives `repeatN` a parameter for the captured `k-1`.
The call from `walk` consumes an outer level. Both the call back into
`walk` and the loop in `repeatN` preserve that level. Removing the
first edge leaves just one cycle, the countdown in `repeatN`.

[Verify](../self-host/Verify.tel) uses one symbolic walk for both
proofs. The accumulator determines what to record at a call within
the group. The ordinary check collects decreasing rank pairs and
tracks any explicit running sum on that path. A nested retry starts
with fresh evidence and records both strict and non-strict comparisons.
Each walk consumes the same fuel per task and completed path. Passing
the recording function as a callback used to specialize the entire
walk twice.

[Nested](../self-host/Nested.tel) tries outer spine lengths and
subtree sizes. For the remaining cycles it searches for strictly
decreasing spines. If an outer assignment leaves an unsolved cycle,
the search can try another assignment.
An explicit `decreasing` clause still has to succeed on its own.

There is a second obligation. Every reset of the countdown must fit a
common entry bound. Here the count comes from the unchanged `m`. The
same rule accepts a fold over the current tail of a list. Replacing
`m` with the evolving accumulator `x` breaks the invariant and can
exceed primitive recursion.

At a fixed outer level a call path visits `repeatN` at most `m+1` times
and `walk` at most once. There are at most `n+1` levels. The resulting
[path bound](../proofs/termination-and-fuel.md#bounded-nested-recursion)
of `(n+1)*(m+2)` feeds the Core loop generator. Branching still
uses geometric fuel, which can be expensive even when the loop stops
early. For short known inputs the compiler continues to prefer
specialization.

### Split recursion

In [spread](../test/cases/ok_split.tel) the children have ranks
`q = n / 2` and `n - q` when `n >= 2`. The inequality `2*q <= n`
proves that the first child is smaller. It also allows `q = 0`, which
would leave the second child unchanged. For a positive constant divisor
k, [Symbolic](../self-host/Symbolic.tel) keeps both bounds on the
remainder, `0 <= n - k*q < k`. Now `n >= k` implies `q >= 1`.

[Verify](../self-host/Verify.tel) checks strict descent at each
recursive call. Independently, it sums the child ranks seen so far on
that path. Each branch inherits the same partial sum, then carries its
own total through the continuation. Calls to other groups spend nothing.
Checking every prefix suffices because ranks are nonnegative. Changing
the base case to `n < 1` still conserves the sum, but fails strict descent
at one. Duplicating `n - 1` has the opposite behavior.

[Ranks](../self-host/Ranks.tel) tries the sum certificate for the
entire group at once. With at most b children per invocation and b >= 2,
[CallBound](../self-host/CallBound.tel) can then use `1 + 2*b*m`
calls for entry rank m. The [counting argument](../proofs/termination-and-fuel.md#2-count-invocations-including-zero-arguments)
includes zero-rank siblings. One overlapping path in any member keeps
the general exponential bound for the group.

### Predicting the emitted step

[MachineCost](../self-host/MachineCost.tel) computes the result,
digits time and cumulative allocation of each instruction. The standard
report gives time and a space bound equal to inherited storage plus all
fresh allocation. This covers peak live space even if no cells are
reclaimed. It can be loose for long runs that discard most of their
intermediate results.

Bit widths alone would undercharge an ordinary list. For example, a spine
of eight ordinary pairs costs eight units to inspect, while the numeral
eight has the same spine length and costs four.

Each intermediate value now travels with a second tree, its **shape**.
Replace every numeral, including zero, by zero and retain each ordinary
pair. Even a pair of two zero shapes is nonzero. Hence the shape's
spine length p counts exactly the ordinary cells in the original spine.
For a value of spine length n the work to inspect it is
`p + digits(n − p)`. The predictor computes widths by doubling a
threshold. It never has to traverse a computed numeral one unit at a time.

* At the boundary, equal node count and spine length identify a numeral
  immediately. For other trees a stack traversal computes the shape and
  inherited storage together. A zero head can belong to an ordinary pair.
  The last nonzero head identifies the end of the ordinary prefix.
  Finding it can still require scanning a large numeral nested in the
  input. Computed results inherit their shapes directly.
* A pair compresses exactly when its first value and its second shape
  are both zero. Projections work directly on shapes. Splitting a numeral
  allocates its predecessor, whereas an ordinary pair shares its tail.
* Addition to a numeral keeps shape zero. Addition to a tree with an
  ordinary prefix prepends the same number of zero heads to its shape.
  Dropping k cells also drops k from the shape, walking `min(k,p)`
  ordinary cells. Only a drop past that prefix can allocate a new
  numeral. Division uses the same rule for the remainder and prices the
  quotient and outer pair separately.
* The predictor takes the same branches and loop trips as the step.
  It accounts for the saved input and zero tags in a conditional, each
  fuel test, each split and each rebuilt loop state. The final test on
  exhausted fuel has a different cost from an early stop.

The [build checks](../self-host/BuildCheck.hs) compare client outputs
with independent answers and the Haskell seed. They require equality
with measured time and inherited storage plus cumulative allocation.
Client tests also trace peak live storage. The full rebuild reads both
files back, compares their canonical IDs, checks model and schema, and
repeats a rejection after changing the compiler source.

## Native loop sharing

When compiling saved Core, the [seed backend](compiler.md#native-loop-bodies)
shares repeated loop bodies and emits large private bodies separately.
Inlining every private body can still produce a single function large
enough to dominate compilation time and memory.

For `compile App.tel`, [Machine](../self-host/Machine.tel)
lowers the verified program directly to a [native plan](../self-host/MachineCode.tel).
The same transfer that feeds a bounded iteration in Core becomes a jump
or a return in [x86-64](../self-host/X86.tel). This removes the rank
computation, fuel counter, size metadata and continue flag. The termination
checks, including the common bound on nested resets, still apply.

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
one recursive group therefore share its loop without rediscovering
sharing in a Core tree.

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
budgets for the new executable. Source programs, saved Core artifacts
and the digits predictor format require no migration.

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
quadratic time. The optimization leaves Core and predictor rules unchanged.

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

On x86-64 Linux you can reproduce the object comparison from source
using just the CLI. The first command builds the compiler with the seed.
The second lets that compiler emit its own machine code.

```sh
work=$(mktemp -d)
src=self-host/BuildMain.tel
telomare compile "$src" --seed -o "$work/start" +RTS -A384m -M23G -K1G
telomare compile "$src" --compiler "$work/start" --compiler-cells 240000000 \
  -o "$work/BuildMain" +RTS -A128m -M4G -K1G
for compiler in start BuildMain
do
  telomare compile "$src" --compiler "$work/$compiler" --compiler-cells 240000000 \
    --emit obj --name nl_main -o "$work/$compiler.o" +RTS -A128m -M4G -K1G
done
cmp "$work/start.o" "$work/BuildMain.o"
telomare compile "$src" -o "$work/default" +RTS -A64m -M14G -K1G
cmp "$work/default" "$work/BuildMain"
cabal test build-test --test-options="--native-examples $work/BuildMain"
```

The seed build can require over 20 GiB. The compiler arena size in these
commands applies to compiling BuildMain itself. Small applications usually
fit the CLI default. Compare objects with the same exported name to keep
linker metadata out of the comparison.

With direct zero tests, BuildMain reproduced its own object byte for
byte with 765 functions and 34,889,153 instruction bytes. All 41 native
examples passed. These are reference results for revision `6f9d830`.
With fixed frames and projection forwarding, the bundled, seed-built
and self-built compilers produced identical executables with 787
functions and 27,042,215 instruction bytes. With compact continuations
the compiler reproduced its executable with 796 functions and
22,621,264 instruction bytes. With live root maps and slot reuse it
reproduced its executable with 803 functions and 22,512,376 instruction
bytes. With inline arithmetic, the bundled and self-built compilers
produced identical executables with 803 functions and 23,711,777
instruction bytes. With single-result division, the self-build reproduced
803 functions and 24,120,156 instruction bytes. Sharing adjacent quotient
and remainder bindings brought the total to 24,355,169 instruction bytes
with the same function count. With parallel scheduling and the span
forecast the compiler reproduced 807 functions and 25,922,666
instruction bytes.

## Regression policy

Use the [fixture comparison](../self-host/README.md#bundle-checks) for
the untyped kernel and [typed CLI comparison](../self-host/README.md#typed-cli-comparison)
for modules. Keep minimal regressions with the suite that checks the rule.

The typed comparison has matched 112 accepted programs, 268 rejections
in the expected module and 73 streams across 905 steps. A rejection in
the right module can still mask a different error. For example, diagnostic
99 covers both an ill-typed law result and failure to prove a law.

### Criteria for switching compilers

* Run [positive and negative cases](../test/cases), [typed CLI tests](../test/cli/Typed.hs),
  examples and the compiler sources through both compilers. Track unsupported
  cases separately. A negative test passes only if it reaches the intended
  check. When the reasons appear to differ, vary the example to isolate
  the rule. Check a valid neighbor as well. Matching diagnostic wording
  or numbering is unnecessary.
* Compare output **and next state** over streams, resumed states and
  malformed trees with exact sizes. For costs, run the existing
  [measurement checks](../test/Main.hs) against the emitted step under
  its own model. Different valid lowerings can have different costs.
* For each blocker, save a failing example, the rule or resource involved,
  a workaround and its measured cost. Try a library or compiler fix first.
  If the language must change, update the specification, proof arguments
  affected, seed compiler and positive and negative tests together.
  Rebuild from the seed and repeat the last passing milestone.
