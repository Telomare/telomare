# The native backend

[Compiler](compiler.md) · [Optimizer](optimizer.md) ·
[Correctness and accounting](../proofs/native-recursion.md) ·
[Measurements](../bench/native/EXPERIMENTS.md)

The backend turns an [optimized program](optimizer.md) into x86-64 code and
into programs that forecast what that code will cost. How it got here, with
what was tried and dropped, is in the [history](history.md#native-code).

## From a program to a plan

[Machine](../self-host/Machine.tel) lowers a verified program to a
[native plan](../self-host/MachineCode.tel). Calls and resumes become
jumps or returns in [x86-64](../self-host/X86.tel). Ranks justify
termination during checking. The loop itself does no rank computation.
See the [nested recursion argument](../proofs/termination.md#nested-recursion)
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
[positive divisor example](../bench/native/EXPERIMENTS.md#where-automatic-sharing-could-help). It can skip a match to limit
search work. Only these comparisons go through the functions in order.
Collecting the decisions of a function doesn't depend on the others. Neither
does rewriting it, because the comparisons fix the numbers of all extracted
functions first. Both are maps. See the [measurements](../bench/native/EXPERIMENTS.md#integrated-native-sharing)
and the [slot argument](../proofs/native-recursion.md#shared-conditional-expressions).

The native path follows projections through known pairs before the
backward liveness pass. This lets it drop the boundary tuple when
`step` immediately destructures it. A pair that escapes still gets built.

## Frames and pending calls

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

## Emitting a function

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
the frame width, writes the ELF file and links it with the C runtime. The emitter places simple operands directly in argument
registers. Within straight code it remembers whether RAX or the flags still
hold the value it stored last. There is
[no global register allocator](#the-register-convention).

## Forecasts

[NativeCost](../self-host/NativeCost.tel) translates that same plan
into an executable recurrence for the [native meter and cell bounds](execution.md#forecasting-a-native-step).
See the [termination and accounting argument](../proofs/native-recursion.md)
for its invariants and limitations. A budget belongs to one executable.
Recalculate it after compiling the application again.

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

The summary can't assume that the final sum is an immediate numeral. A
two-link list with an accumulator starting at `2^63-1` would break that. Counting every link as a numeric decrement would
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
of the accumulator. The [FibBatches benchmark](../bench/native/EXPERIMENTS.md#predicting-repeated-batches)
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

## Inline arithmetic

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
[benchmark](../bench/native/EXPERIMENTS.md#sharing-quotient-and-remainder)
and [allocation argument](../proofs/native-recursion.md#the-native-recurrence).

The plan uses a separate `DivPart` constructor because the runtime's
quotient and remainder opcodes 6 and 7 already name portable library
functions in `Use`. The projection check stays in its own function because
one nested pattern over the layout, operation and suffix made the compiler
[too slow to build](history.md#a-pattern-that-did-not-compile).

## The register convention

Generated code has a [convention of its own](../self-host/README.md#bundle-protocol).
Calls between routines are direct and take no prologue, helpers return in
RAX, and refusals [drop the native stack](../proofs/native-recursion.md#records-of-pending-calls).
A routine needs no test after a call. The runtime's entry points hold the
bridge to C in one place.

A numeral or a bit needs no tag test, and a comparison stays in the flags
until something else reads it. The runtime asks for huge pages when a field
array takes at least 64 MB, because the collector and the program both follow
pointers across all of it.

The walks over a plan list every constructor. A wildcard once hid a new form
from the time forecast, which then lost the cost of a call. Anything
unexpected is now an error.

## Scheduling independent calls

For [ordered list reductions](../bench/native/EXPERIMENTS.md#what-the-compiler-chooses),
the choice happens earlier, while the implementation argument is still
available. [Pipeline](../self-host/Pipeline.tel) tries the split schedule
first and retains the ordinary definition as a fallback if verification
fails. Each candidate gets fresh specialization and proof results.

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

### Memory of a task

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
