# Direct recursion and native resource bounds

This is an informal argument for the plans produced by the self-hosted
[compiler](../self-host/BuildMain.tel). It assumes the source verifier,
the lowering rules below and the x86-64 runtime implement their contracts.
An arbitrary native reply from a compiler supplied by the user still
requires trust.

## Where termination comes from

[Verify](../self-host/Verify.tel) constructs a `Certified` value only
after checking the specialized program. If specialization retries, the
result contains the new program and its own order assignment.
[Machine](../self-host/Machine.tel) groups the instances before
discarding proof-only code. Erasure can remove edges and cannot add
recursive calls. No consumer needs to reconstruct a measure from the
inspection stream. This is an internal interface, without a separately
replayable certificate.

Fix an input. The [descent argument](termination-and-fuel.md) gives a
finite tree of invocations in each group, including for overlapping
children and nested resets. Calls outside the group follow the acyclic
order of components. Each invocation has a finite body. The native
lowering needs these facts even though it never computes the size of
the call tree.

At each member label the frame binds its actual arguments. At a
resume label slot zero contains the result. The top of the stack
holds that label's captured values, followed by the pending outer
continuations. Restoring those values completes the environment
needed by the suffix.

* A local binding extends the environment. A branch runs its predicate
  once and enters the selected arm. A branch with a shared suffix can
  save that suffix just as a call can.
* A tail call replaces the arguments and keeps the pending suffixes.
  A non-tail call saves its label and live registers first. The callee
  executes under the same invariant.
* A return to an empty stack finishes. Otherwise it consumes the top
  frame, installs the result and resumes the saved suffix exactly once.

Induct on the finite invocation tree and within a body on the remaining
source expressions. After each child finishes, evaluation advances past
its call site. Restoring a parent can **increase** the rank. Requiring
every machine jump to decrease would reject ordinary recursive folds.
The induction establishes both termination and the same result as
evaluating the body with ordinary calls, assuming sufficient resources.
The same transfers have a bounded interpretation for Core.

### Shared conditional expressions

[Sharing](../self-host/Sharing.tel) operates on framed value
expressions after verification. It visits bindings and decisions in
preorder. Each candidate spans a contiguous interval. Removing nested
intervals leaves disjoint replacements, so scanning and rewriting
agree on the next position even when a whole subtree becomes a call.
Arm sizes only guide the search. A match checks the operators, branch
order, literals, callees and slot references. It excludes scheduler
operations and reads of the implicit machine input.

Under `d` local bindings a slot below `d` still denotes the same local.
Every other read names an input `i-d` at the extraction site. Pass each
distinct input once, in order of first use, and replace its reads by
`d` or `d+1` according to argument position. The right-hand side of a
binding uses the old depth and its suffix uses the extended depth.
Induction on the expression gives the same result for each occurrence,
even when the actual slot values differ. Passing slots evaluates no
branch early.

The helper is a single return inserted before its first caller. All
its callees precede that caller in the original plan, and none of its
code contains a recursive transfer. Thus the dependency order remains
acyclic. The pass discards the rewrite if the longest chain of named
bodies exceeds 480, reserving 32 of the runtime's 512 calls for the
low-numbered support routines. Execution and both resource forecasts
consume the same final plan, including argument construction and the
additional entry debit.

### Fixed frames and parallel assignment

[RuntimeBlock](../self-host/RuntimeBlock.tel) records the two operands
of a known pair under its unique register. Replacing a projection by the
corresponding operand preserves its value, including when the pair
compresses into a numeral. Copies point directly to the resolved operand.
Each branch inherits the facts available at its entry. Branch-local facts
cannot reach a sibling or the join. The backward liveness pass retains
the pair itself whenever another consumer still needs it. This happens
after verification and before constructing the native plan.

For a binding of register `i`, let `L` be the free registers of the
surviving suffix. A dead binding disappears. Otherwise the capture set
is `L` minus `i`. The backward pass adds reads of the operation to that
set to obtain liveness *before* the binding. At a choice it adds the
predicate and the free registers of both arms. These additions happen
after recording the capture set. A register used only to enter a child
is therefore available until the jump and absent from the continuation.
The result supplies `i` on return. Unique register names and lexical
scope ensure every other member of `L` is available before suspension.

The same ordered list determines both the pushed fields and the slot
indices in the suffix. A push prepends the tag and fields to the
previous stack. The tag selects a block with a static field count.
Popping fields in order places them in reverse order above the result,
exactly the order used to translate the suffix. The pop never tests a
field for emptiness. A zero field is data, and a nonempty frame with
tag zero still has a nonzero right-spine length. Compression preserves
both projections. This also handles a stack of repeated empty frames.

At entry to a group the incoming argument list has length
equal to the arity. Any compressed suffix is therefore an immediate.
Unpacking it into consecutive frame slots needs no fresh cells.
Every member shares enough slots for the largest arity and a resumed
result. Each transfer clears unused payload slots, so a narrower member
cannot retain old arguments even if the next header demands every slot.
The stack slot stays rooted until a replacement is complete. Each
restored field becomes a root before advancing the stack pointer. The
boundary is different. It contains arbitrary trees and wide sizes, so
the predictor prices the four projections explicitly.

A back edge reads every argument from the old frame before installing
the next frame. Unchanged slots can stay in place. For up to four
changed operands already in slots or small immediates, the emitter
loads all sources into volatile registers before any store. This
sequence contains no call or collection. Otherwise the emitter stages
all results above the current frame. Each completed result remains a
root while the next operands can allocate. The final copies
make no calls. Both paths implement simultaneous assignment, even for
permutations and repeated sources.

### Roots in an active frame

The [emitter](../self-host/X86.tel) keeps each frame access symbolic
until it knows the slots that can be read before their next write. Walk
the fragments backwards. A read adds its slot, a write removes it and
taking an address leaves the set unchanged. For a branch, start both
arms with the demand after the join. Their union is the demand before
selecting the arm. The full parameter vector suffices at a recursive
back edge, including unchanged parameters. A restart passes its state
in RAX. A bounded Core loop also preserves its enclosing slots and fuel.
These boundary conditions avoid iterating to a fixed point. The emitter
requires the live set at function entry to be empty.

A successful helper writes its result to slot `d`. Refusal exits the
function. In either case the old contents of `d` need no protection
for the suffix. The other slots live across the call form its root map.
Operand loads precede the call and count as reads. During the call the
helper protects any operands it still needs through collection. For a
nested dispatch, the callee takes over the argument and `nl_x86_call`
saves the caller's map index. The [collector](../runtime/c/newlang_arena.c)
uses the saved indices to trace all suspended callers.

The fixed header keeps its original indices. A local binding begins
with the store after its right-hand side. At that point every live
outer value, including a partially evaluated operand, retains its
physical slot. Assign the local the first unused slot above the header
and put fresh temporaries above the highest occupied slot. Thus distinct
live values still have distinct slots. Only header slots are mutable
across bindings. The local cannot escape its scope, and any outer value
needed afterwards has kept its slot throughout. Applying this layout
to both displacements and root sets makes each marked bit refer to the
same value the code will read.

To find that first unused slot, let `lo` be the header width and `k`
the number of surviving non-header values. Their physical indices are
distinct and at least `lo`. If all are below `lo+k`, they fill the
entire prefix and the first vacancy is `lo+k`. Otherwise the search
maintains at most `k` distinct indices at or above `lo`, so a vacancy
exists in the inclusive range `[lo,lo+k]`. With `k = 0` return `lo`.
For positive `k`, count the indices below `lo+h`, where `h = ceil(k/2)`.
If fewer than `h` are present, the first vacancy lies in those `h`
slots. Keep just those indices and set `k` to `h-1`. Otherwise all
`h` slots are occupied. Drop their indices, advance `lo` by `h` and
reduce `k` by `h`. Both bounds are at most half the previous bound.
Thus the search visits a linear number of list elements in total,
independent of the order of the indices or the size of the largest gap.

These choices change neither the instruction debits nor the number of
fresh allocations. A smaller root set can let collection recover cells
earlier. The allocation bound remains conservative. Physical frame
storage is accounted for separately by the module's slot counts.

Stopping a bounded loop early still requires constructing its initial
fuel. For example, a function can return immediately above 100 and
otherwise branch on `n-1` and `n-2`. At `n = 2^64` even writing the
geometric fuel in binary is infeasible. The [regression](../self-host/BuildCheck.hs)
checks the direct return under a small budget and forces a refusal and
rollback on a later branching input.

The table compares the self-hosted backend at `6f9d830`, the initial
direct lowering and the version with fixed frames and projection
forwarding on x86-64 Linux. Each row starts from state zero. The list
examples receive 1,000 ones. The early return uses the regression above.
The step ran with enough arena space to avoid collection. Fresh cells
are the increase in occupied cells across dispatch. Debits are units of
the runtime instruction meter.

| Program and input | Original debits | Direct debits | Fixed debits | Original fresh cells | Direct fresh cells | Fixed fresh cells |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| SumList | 1,009 | 1,008 | 1,003 | 5,013 | 3,009 | 1 |
| Length | 3,009 | 2,008 | 2,003 | 13,011 | 11,010 | 11,003 |
| Gcd (10946,6765) | 28 | 27 | 22 | 126 | 85 | 21 |
| Early return at 1,000 | 1,010 | 8 | 3 | 9,319 | 11 | 5 |

At `2^64`, with 256 cells and 40 debits, the previous executable hit
`InstructionLimit`. Direct execution returned 7 in 8 debits, falling
to 3 debits with the new entry frame. The benefit
depends on the program. A source traversal of all the zero heads of a
huge numeral still takes one visit per head.

## The native recurrence

[NativeCost](../self-host/NativeCost.tel) translates the same
[plan](../self-host/MachineCode.tel) that goes to the emitter. A
described computation yields `(value, (debits, fresh))`, extended
with [retained and temporary bounds](#composing-serial-calls) when
using peak summaries. Composition passes on the value and adds both
counters. Branches add the predicate and the selected arm. A call
invokes the translated definition.
On a transfer the accumulator describes the work through the current
state, including the next header debit on a restart. The induction above
applies unchanged after projecting away the counters.

The meter charges one per emitted function entry and one per recursive
header visit, including a resume. All source parameters, captures and
locals are fixed-slot reads. The predictor represents these slots as a
list. Updating an existing root prices the expression in the old frame,
replaces one element and leaves the other indices unchanged. The
predictor's own list operations, instructions and allocations are excluded.

The fresh-cell rules follow the [arena representation](../runtime/c/newlang_arena.c).

* A newly constructed ordinary pair costs one cell. A compressed
  numeral below `2^63` costs zero, otherwise count its 64-bit limbs.
  A literal pays for each wide doubling and increment of its prefixes.
  The tail of an ordinary pair shares storage. A numeral predecessor
  can allocate the limbs of its result.
* Local reads, slot updates and fixed frame transfers allocate nothing
  beyond the cost of computing their operands. A continuation push
  prices a pair for the tag and one for each captured field using the
  ordinary pair rule. A pop prices the corresponding projections.
  This covers compression even when a stack suffix is a numeral.
* Binary arithmetic receives operands directly. Charge a numeric
  result's limbs, allowing overcounts for reused suffixes. Addition onto
  an ordinary tree allocates one pair per element of the right operand's
  spine. Full division can allocate the quotient, remainder and outer
  pair. A single-result division pays only the selected result's limbs.
  A call with an actual argument tuple also pays to construct that tuple.

After verification, the [native translator](../self-host/Machine.tel)
can replace a division and the adjacent projection of its result with
`DivPart`. The projection must read that very register and its live set
must exclude the register. Thus no later use observes the pair, including
through a saved continuation. Both operands still refer to the original
environment. The quotient is a numeral. A remainder that is an ordinary
tree shares a suffix of the dividend and costs no fresh cells. A wide
remainder may also share storage, so charging its limbs is conservative.

For two immediate operands the emitter can discharge this rule without
a call. Each operand is in `[0, 2^63)`. Their sum fits in 64 unsigned
bits, so bit 63 distinguishes exactly the sums that require a limb.
The signed product is nonnegative, so the overflow flag of two-operand
`IMUL` is clear exactly when the product fits in 63 bits. Testing only
the truncated product would miss `2^32 * 2^32`. Subtraction with an
unsigned borrow returns zero. Both comparisons return zero or one.
For a positive immediate divisor, unsigned `DIV` with a zero high word
cannot trap. The quotient is at most the dividend and the remainder is
less than the divisor. A raw zero divisor takes the helper path, returning
zero for the quotient and the original dividend for the remainder.
Every successful inline result therefore costs zero fresh cells.

A tagged input or overflow branches to the original helper with both
operands intact. The call uses the same root map and refusal path as
before. Both paths evaluate the inputs once and add no meter debit.
The recurrence needs no branch for the representation test.

Two consecutive fixed-frame bindings can share `DIV` when they select
opposite results and both operands resolve to the same slots or immediate
constants. Resolve the second binding with the first result in scope.
Equal source indices alone would be unsound because introducing a local
shifts the indices. These operand reads have zero allocation and debit.
The fast path stores one result from RAX or RDX and leaves the other in
RAX for the next store. No call intervenes. On the fallback path, the
second call reloads the operands, making them live at the first call.
The first result occupies a local distinct from the second call's output
slot and stays rooted across that call if the suffix needs it. Thus the
sum of the two original single-result charges covers both paths.

For the general live-cell bound add fresh allocation to an upper bound on the
initial roots. Count the boundary pair, its size and payload pairs, the
two size numerals and both trees. Include the operands even if a pair
compressed. Count sharing once per occurrence. This covers any subset
remaining live after collection. Counting every logical node of a wide
numeral would give an unusable reserve. Instead, divide a positive
numeral repeatedly by `2^64` to count limbs. For the tree traversal,
give each pending tree weight `2 * nodes + 1`. Splitting an ordinary pair
decreases the sum by one and consuming a numeral removes its full weight.

The [executable forecast](../docs/execution.md#forecasting-a-native-step)
can itself exhaust its limits. It follows the actual computation and
can traverse a shared subtree many times. The bounds apply to successful
native dispatch, excluding host processing and scratch storage. They do
not bound elapsed time, physical memory or the predictor's own work.

### Countdown equations

For [instruction-only predictions](../docs/execution.md#predicting-instruction-debits),
[NativeEquation](../self-host/NativeEquation.tel) counts visits to the recursive
component header. The live register body still distinguishes a recursive
call from its continuation. The lowered jumps alone would require
reconstructing that distinction from the stack.

Consider a regular single-member component with a final decision on a
parameter of spine length `n`. The test is `n < k` (including equality
to zero for `k = 1`). Both arms are straight-line sequences. The base
arm makes no calls. The other arm has a nonempty list of self-calls,
each passing `n - d` in the tested position for a literal `0 < d <= k`.
The proof follows the register defining that operand back to subtraction
or a right projection from the tested parameter. Since this arm runs
only at `n >= k`, subtraction cannot saturate early. No other argument,
returned value or intermediate arithmetic can change the call schedule.

Let `b` be the number of self-calls and `r` the number that save a continuation.
The test for a direct return is shared with [Machine](../self-host/Machine.tel).
Each invocation enters the header once. Each saved continuation resumes
exactly once, and the final decision needs no continuation of its own.
Each of the `A(n)` non-base invocations accounts for `b` child entries
and `r` resumes. Including the initial visit gives the exact header count
`V(n)`. Count repeated children separately.

```text
A(n) = 0                              if n < k
A(n) = 1 + sum over calls A(n - d)    otherwise
V(n) = 1 + (b + r) * A(n)
```

With one call, there are `floor(max(0, n - (k - d)) / d)` non-base
invocations. With several calls, put `w = max d`.
At the start of iteration `i >= k`,
slot `j` holds `A(i - j)` for `1 <= j <= w`. Initialize every slot
to zero since `w <= k`. The parallel transfer reads all the requested
slots before shifting and inserting the new sum. After
`max(0, n - (k - 1))` iterations slot one holds the answer, including
when the input is below the cutoff. Limit the width to 16 to keep a
large literal from expanding into a large generated frame.

Before adding work in other components, each external call into the
component costs `1 + V(n)`, including its function entry.
Check the shared plan for added calls before using the
equation, since an outlined helper would cost another entry. The closed
formula adds no predictor debits. Each call of the rolling table costs
the predictor two plus the iteration count, including the helper entry
and its final visit. Arithmetic on growing integers can still take time.

### Structural recursion

[Descent](../self-host/Descent.tel) identifies the operand of a projection
and the amount of a constant decrease. The termination proof can forget
which child was selected once it knows the parent is nonempty. An exact
equation needs that distinction. For a nonempty pair `(x,xs)`, the right
spine of `xs` is shorter by exactly one. The spine of `x` can be longer
than the parent's. This makes taking the tail a unit countdown, even for
lists with nonempty heads. With one such call per link, the step costs
`3 + (1 + r) * length` when there are no other calls in the step.

For the tree rule the test must distinguish exactly the empty tree.
Keep the same straight-line arms and count the actual self-calls, following
each argument in the tested position back to its defining register. Require
one direct left projection and one direct right projection of that same
parameter, in either order. Two calls on the left child both decrease,
yet skip the right subtree. Termination alone cannot certify the cost.

Write `N(t)` for the number of pairs and `V(t)` for the number of visits.
For a pair, `N((x,xs)) = 1 + N(x) + N(xs)`. The base case visits once.
Induction on the tree gives

```text
V((x,xs)) = 1 + r + V(x) + V(xs)
          = 1 + (2 + r) * N((x,xs))
```

Equivalently, there are `N` internal calls and `N + 1` leaf calls.
This is the existing unit countdown equation with fixed charge `2 + r`
and argument `N`. The step and component entries add two more debits.
The [Tree benchmark](../bench/native/Tree.tel) saves two continuations
per pair, giving `3 + 4 * N`.

The [boundary](../spec.txt) supplies exact sizes for state and input.
In the four boundary slots each size precedes its payload by two slots.
Local bindings shift both indices equally. For other trees the predictor
uses the runtime node counter. Both paths count shared subtrees once per
occurrence and compressed numerals by their logical size. The
[native tests](../self-host/BuildCheck.hs) check the emitted references
to the counter as well as the resulting predictions.

### Nested calls

The recursive arm can also contain calls into previously summarized
components. Straight-line execution fixes how many times each call site
runs per non-base invocation. The base arm must remain call-free. A
callee's cost includes its own entry and initial visit. It never includes
the step entry. Each equation depends only on earlier equations, so we
can substitute these costs by induction in definition order.

For each callee, retain only its tested argument and the extra parameters
needed by its own nested calls. A constant or a parameter passed through
unchanged on **every** self-edge is invariant. An accumulator can change
freely if the callee's summary ignores it. If two calls to the same
function have identical required operands, evaluate the equation once
and multiply by the number of calls. This preserves the debit even when
the discarded results differ.

Let `C` be the sum of invariant call costs per non-base invocation.
The total for a regular component is `2 + (b + r + C) * A(n)`. When
`A(n) = 0`, skip evaluating `C`. For example, in
[FibBatches](../bench/native/FibBatches.tel), each call to `fib 18`
costs 16,722. The outer loop has one tail call, so the step costs
`3 + (1 + 2 * 16722) * n`. Multiplying the entire inner step cost
would charge two spurious step entries per batch.

For one unit decrement with cutoff one, the successive arguments are
exactly the nonempty suffixes of the original spine. The predictor
can sum additional costs that depend on each suffix, its head or its
tail. The accumulator starts at zero. After each link it contains
exactly those costs for the consumed prefix. This covers numeric
countdowns as well as folds over data. Varying costs on a branching
traversal, an unknown required operand or an unsummarized callee cause
the enclosing call to use the ordinary recurrence.

[Batched maps](../self-host/Bulk.tel) have a different fixed cost.
For `n` elements and batch width `w`, the driver pays one entry,
`n + 1` gathering visits, `floor(n/w) + n % w + 1` dispatch visits
and `n` callback entries. Each leftover element runs individually.
Add the element costs as above. Reversal preserves their sum, and the
kernel has access only to the element and invariant captures. Check
both the driver and callback for unaccounted helpers after sharing.

### Composing instruction counts

The step pays one entry debit for the whole record. Charging it in each
equation would double count it for `fib n + fib (n+1)`. Conversely,
restricting equations to the final output call lost the shortcut even
for `1 + fib n`. The [measurements](../bench/native/README.md#instruction-prediction)
show both cases.

After sharing, the step is a framed expression. Calls occur as bindings
or results, with operands already evaluated. Fixed slot reads, projections,
primitives and pair construction have zero debit. For each expression the
backwards pass requests its whole value, only the state field of the step
result, or no value. It always requests the debits. Its invariant on a
successful dispatch is that the requested fields agree with execution
and the debit is exact.

* A primitive whose result is unused needs no operands. A retained
  operand marks the slot it reads as live. A state request on the final
  pair needs only its first operand.
* For a binding, visit the suffix first. If the new slot is live, request
  the bound value. Add the binding's cost once regardless of the number
  of reads. Slots keep their original positions. An expression containing
  calls returns a pair of value and debits, so reads of its bound value
  project the first field. A call-free expression returns a plain value.
* A decision retains the predicate and the union of the outer slots
  needed by the two arms. Only the selected arm runs. A call-free
  decision with an unused result can disappear with its binding.
* For a call with no value demand and a valid equation, request its
  measure and required parameters. Otherwise request every argument
  and use the [constant increment summary](#constant-increments) when
  available, falling back to the [ordinary recurrence](#the-native-recurrence)
  for the value and debit. Allocate the visit equation's helpers above
  all metered routines and their private fallbacks. This allows both
  kinds of use of the same function within one step.
* Ignore scheduler notifications and take the serial call at a worker
  result check. The [parallel schedule](#independent-calls) preserves
  logical debits, including the work done by a worker.

Induction over the entry expression gives the exact successor state and
debit count. Induction over records then gives the stream result for
matching initial states and inputs. The [CLI tests](../test/cli/Main.hs)
compare predictions with runtime debits under tight predictor limits.
The cell and [span](#work-and-span) forecasts share a stricter check
for binary sums. Both need the value as well as the visit count.

### Serial peak space

[NativePeak](../self-host/NativePeak.tel) uses the countdown equation
for a single-parameter component with cutoff two, two self-calls, two
resumes and no external calls. The base returns the parameter, zero or
one. The other arm only subtracts small constants from the parameter,
makes the calls and adds their two distinct results. Check again after
sharing for new calls. An equation for visits alone would also accept
a product or an arbitrarily large base constant. Neither would justify
the following bound on result width.

Write `A` for the non-base visit count from the [rolling window](#countdown-equations).
Two more slots hold the corresponding return values. Start them with
the two leaf values at ranks one and zero. At each advance add the
values at the same two lags used for visits, omitting the extra one
that counts the parent. This gives the exact result by induction.
Return the rank-zero leaf directly when the input is zero.

There are `A+1` leaves, so every result is at most `A+1`. Let `L` be the
limb count of `A+2`, zero for an immediate numeral. This covers each
addition and the possible increment when pairing the result with
state zero. For a nonzero state the output costs one ordinary cell.
Let `E` include this output charge, one argument link for a nonzero
argument, and the limb counts of the two boundary pairs for splitting
compressed wide values. Let `I` be the inherited bound above.

Each suspension pushes a label and one link per live register. Let
`p` and `q` be these two frame sizes, `M = max(p,q)` and
`D = max(0,n-1)`. Require `n*M < 2^63`. This makes the rank
and all decrements immediate. Even if every pushed field is zero,
a compressed stack of at most `D*M` links and all its tails are
immediate too. Count every link as a cell to allow for ordinary pairs.

```text
step debits       = 3 + 4*A
fresh cells      <= E + A*(p + q + L)
serial live cells <= I + E + D*(M + L) + 3*L
```

The three fixed debits cover the step, the component entry and its
first visit. Each internal node pays for both children, both resumes,
both pushes and one sum. At most one child is active at a time in
serial execution. Each edge decreases the rank by at least one and
rank one saves nothing. The first frame is popped before the second
is pushed. During construction its new links share the previous
stack, and restoring a capture advances the stack pointer in place.
Only the transferred slots survive a jump. Thus even a partial push
fits in the path bound. A pending frame can retain at most one wide
child result. Three more limb allowances cover the current addition's
operands and result while it is being built.

For immediate results with `L = 0` the stack term is linear in the
rank. Wide values can require more. With multiple workers the two
children can be live together, so use `I` plus the cumulative bound.
The [measurements](../bench/native/README.md#serial-peak-space) exercise
the serial bound under collection. An occupied-cell counter in an
arena without collection would include unreachable frames.

### Composing serial calls

The private report for a binding normally holds its exact value and debit count,
a cumulative allocation bound `F`, a retained bound `R` and a temporary
allowance `P`. An [output-only summary](#bounded-arithmetic-loops)
may substitute a value with the same output charge. The binding needs
at most `R + P` new live cells, of
which at most `R` can survive its return. For the binary call above,
excluding entry and argument costs, these are

```text
debits = 2 + 4*A
F      = A*(p + q + L)
R      = L
P      = D*(M + L) + 2*L
```

The returned numeral is the only new value that can escape. During the
call its allowance contributes the third limb budget in the peak proof.
For ordinary primitive operations, take `R = F` and `P = 0`. The argument
spine has one ordinary link per position through the last nonzero
argument. The remaining suffix compresses into its length. Charge the
spine exactly once on either path.

Add debits, `F` and `R` across successive bindings. Take the maximum
of their temporary allowances. While a binding runs, all earlier
retained bounds are still available and no earlier temporary allowance
is needed. This rule can count values long after their last use.
Taking the maximum of the two entire peaks would miss a wide result
held across a second call.

Keep one slot per source binding. Free operations supply plain values.
Reading a paid slot projects the value and adds no second charge.
An induction over the bindings gives the exact state, including a
state computed by a summarized call. The final pair uses the ordinary
pair charge. Add one step debit, the split charges for both boundary
pairs and the inherited reserve as above. With multiple workers use
the cumulative allocation in place of `R + P`.

### Summaries inside the recurrence

Give every routine in the peak predictor the same report layout.
The caller charges argument construction once, before entering the
callee. At the step boundary and in a repeated sum it can count the
links directly. Inside the recurrence it prices the actual tuple
expression, including any allocations from evaluating its operands.
Charging the tuple again in a summary would double-count these links.

Process definitions in dependency order. For an exact summary,
give the translated recurrence a private key and install the guarded
summary at the original key. A failed guard calls that private
recurrence on the same arguments. Its calls to earlier routines still
use their public keys. Recursive transfers within the component are
local jumps, so no dependency leads back to the guard. By induction
on the definition order each ordinary call obtains the correct value
and report on either path. An [output-only shortcut](#bounded-arithmetic-loops)
gets a private key instead. Only the entry's demand analysis can
select it. A nested caller may use the value to choose its next jump.

Inside an ordinary routine, maintain the combined charges of the
executed prefix alongside the current frame. Extend the prefix by
adding debits, fresh and retained cells and taking the larger temporary
allowance. This operation is associative with zero as identity.
The [serial composition rule](#composing-serial-calls) therefore applies
through a binding, a selected branch, a saved continuation or a loop
transfer, regardless of how the grouping changes. A temporary allowance
belongs to a completed subcall. The recurrence retains its own frame
allocations, including those still live during a subcall.

For an [ordered map](#ordered-maps) the driver still pays for gathering,
callback arguments, visits and output construction. Every callback
can reuse exact summaries with its own inputs. In serial execution
one lane's temporary stack is gone before the next starts, even while
its result survives. Keeping only cumulative allocation at the callback
boundary would lose this property. With several workers, the cumulative
bound covers simultaneous stacks as before.

### Conditional reports

A decision in the step entry tests an atom. A call or arithmetic
operation supplying that atom has its own binding. The binding pays
once and the test reads only its value. Both arms start with the same
slot layout, including the information about which slots hold reports.
Local bindings in one arm do not shift indices in the other.

If both arms are free, the decision returns a plain value. Otherwise
each arm returns a report, with zero charges for a free arm. Emit the
decision around the two computations. Building a pair of reports and
then selecting one would execute both, potentially exhausting the
predictor's budget on a path the step never takes. The selected report
supplies both the value and the costs to the common suffix, even when
the suffix reads the value repeatedly or uses it as the next state.

For an unsupported expression, reconstruct the ordinary interpreter's
slot vector from the values of the current bindings in index order.
Project the value of each paid slot without adding its charges again.
The vector exists only in the predictor. Run the ordinary recurrence
at the same frame depth, preserving nested call summaries. This gives
the same interface to the suffix as a summarized expression. Induction
over nested bindings and tests therefore preserves the serial composition
rule on the executed path.

### Space for structural counts

Start with a [structural visit equation](#structural-recursion) for a
single component with no outside calls, and check the shared routine
for added helpers. The schedule alone gives no result or space bound.
For example, replacing an increment of one by two preserves every
visit but can change the width of a result.

For a list of right-spine length `n`, both versions of length use
the [constant increment rule](#constant-increments) with seed zero
and stride one. Adding on return costs `2 + 2*n` debits. Carrying
an accumulator costs `2 + n`. For immediate `n` both allocate zero
cells inside the call. The caller pays for arguments and output.

#### Tree height and live frames

For a tree count, require a zero base and a scheduled pair of calls
on opposite immediate children. Start with the child results and one
literal unit. Each addition consumes two distinct available operands
and replaces them with its result. Require the last operand to be
the return value. This admits either association of the sum.
The first suspension saves just the second child, the second just
the first result. Both save a label.
Record the order chosen by the scheduler. For `N` nodes the guard
`2*N < 2^63` ensures that all numeric subtrees, partial counts and
compressed stacks are immediate. Otherwise use the ordinary recurrence.

[NativeTree](../self-host/NativeTree.tel) visits each pending subtree
with its nesting depth and the number `L` of ordinary stack cells
above its caller's empty stack. A stack is numeric exactly when
`L = 0`. A pair on an ordinary stack always allocates. On a numeric
stack, a zero field compresses and a positive field allocates. This
gives the two edge costs at each node.

| Edge | Cost on a numeric stack | Cost on an ordinary stack |
| --- | --- | --- |
| First call, tag zero | 0 if the second child is empty, otherwise 2 | 2 |
| Second call, tag one | 1 if the first child is empty, otherwise 2 | 2 |

The first result is zero exactly when its subtree is empty. The first
frame has been popped before the second is built. Thus each child
inherits `L` plus its own edge cost, and both edge costs contribute to
cumulative allocation. Each edge increments fork depth by one. All
edge costs are nonnegative, so the maxima at empty children cover
every intermediate stack, including partially constructed frames.
The result is immediate, so no stack cells escape.

A numeral `m` represents a chain of `m` right edges. Add `m` to the
node count and consider the incoming depth plus `m` for height. At
`m = 0` the peak is `L` and no cells are allocated. For `m > 0` the
same edge rules give the following totals in one step.

| Incoming stack and order | Fresh cells | Peak including incoming stack |
| --- | ---: | ---: |
| Ordinary, either order | `4*m` | `L + 2*m` |
| Numeric, right first | `2*m - 1` | `min(2, 2*m - 1)` |
| Numeric, left first | `1` if `m = 1`, otherwise `4*m - 1` | `2*m - 1` |

Right first compresses the entire descent. The second frames run
one at a time and the deepest saves zero. Left first visits an empty
child before each descent. At the root the saved zero compresses
under tag one, leaving an ordinary stack for the rest of the chain.
For a singleton both orders have two empty children.

Expanding an ordinary pair replaces it with two strict subtrees.
Consuming a numeral finishes its whole subtree. Each occurrence of
a shared value contributes separately. The walk yields size `N`,
height `H`, fresh cells and serial peak. The result is `N`. The
[closed event](#summarizing-a-complete-fork-tree) is
`(2 + 4*N, 2 + 2*H, N, H)` since each node contributes two transfers
and two resumes, and each path takes one of each per level. The
caller charges its own tuple and the step entry as usual.

### Constant increments

Use the [visit equation](#countdown-equations) to prove one recursive
edge per non-base visit, a unit decrease, cutoff one and no other
calls. Recheck for added calls after sharing. A countdown subtracts
one from a numeral. A list traversal takes the right projection of
any nonempty input. In either case the initial right-spine length
`k` gives the exact number of transfers. Multiplication by one
measures this length once, including a compressed numeric suffix.

Require one addition of a literal `0 < c < 2^63` in either operand
order. Check its input and destination according to the schedule.

* **Carry** has two parameters. The recursive arm computes exactly
  the unit decrease and the addition to the accumulator. Both results
  must occupy the corresponding argument positions on the back edge.
  Either parameter or evaluation order works. The base returns the
  accumulator. Guard its initial value `x` as a numeral because
  addition on trees can build pairs.
* **On return** has one parameter and an immediate base literal `x`.
  The recursive arm takes the unit step, calls itself, adds `c` to
  that result and returns the sum. Its only suspension saves no
  registers. The tag is zero, so each push increments a compressed
  stack and each pop decrements it.

After `i` additions the value is `x+i*c`. Both schedules give exactly
`x+k*c`, including when it supplies a later call or state. Work and
span are both `2+k` with a tail transfer or `2+2*k` with a resume per
link. There are no forks. The caller pays for the argument tuple.
The comparison and immediate literals allocate nothing. At zero trips
the original seed escapes with no new cells.

For each threshold `L = 2^63, 2^64, 2^128, 2^192, ...`, count one cell
for each arithmetic result at least `L`. Write subtraction as monus
(clamped at zero). Among the `k` additions, exactly
`min(k, floor((L-1-x)/c))` results lie below `L`. Let `m` be the
length of the numeric suffix, equal to `k` for a countdown. Ordinary
tail projections share storage, even the projection returning the
first wide numeral. Only the remaining predecessors `m-1` through
zero can allocate. If `k` is immediate these are free. Otherwise
skip the ordinary prefix to obtain `m`. The stack visits sizes
`1..k` on descent and `k-1..0` on return. Write `S = 0` for a tail
transfer. The per-threshold charges are

```text
A = k - floor((L-1-x)/c)
D = m - L
S = ((k+1) - L) + (k - L)    with a resume
fresh    = A + D + S
retained = 1
peak     = min(2,A) + min(2,D) + min(2,S)
```

Visit thresholds up to and including the final sum. Each leaves one
limb of that sum at return. During a transfer the old and new versions
of the sum, cursor and stack can coexist. Earlier versions have no
remaining references because the suspended frames save no registers.
The initial arguments are already covered by the caller. Sum these
bounds over thresholds and use `peak - retained` as the temporary
allowance. With positive `c`, the final sum bounds all three sequences.
Stop at the first threshold above it. For immediate results the
predictor skips the threshold loop altogether.

Pricing every trip at the final width would overcount. For example,
starting at `2^64-8` and adding five twice gives a first sum with
one limb and a second with two. The [native checks](../self-host/BuildCheck.hs)
also exercise wide decrements, long runs under collection and an
update that adds to the wrong parameter.

### Summing list heads

Start with the same visit equation as a carried [constant increment](#constant-increments).
Require the base to return the accumulator and the recursive arm to
project both children of the tested cursor, add the head to the
accumulator and tail-call itself with the tail and the sum. Check the
operands and both destinations before lowering. The tail projection
can run before, between or after the other two operations. Check again
after sharing that the routine calls no helpers.

Guard the initial accumulator as a numeral and require it on the left
of `extendTree`. This operation prepends one empty tree for each link
of the right operand's spine. A numeric left operand therefore stays
numeric and grows by the head's spine length, even for a branching
head. Operand order matters. Starting at two with head `[1,2]` gives
four, while reversing the operands gives `[0,0,1,2]`. A tree seed
can also keep ordinary pairs alive. Both cases use the full recurrence.

Let the cursor contain `p` ordinary links followed by the numeral `m`.
Each ordinary step shares both projections and uses the target addition
to obtain the exact next sum. The remaining `m` heads are all zero.
The sum after the prefix is therefore the return value. Work and span
are each `2+p+m` with no forks or resumes. A discarded result needs
only the visit equation.

Write `w(a)` for the number of wide limbs in a numeral, zero for an
immediate. The ordinary forecast charges `w(a)` for every addition
returning `a`, even when the runtime reuses an operand. Accumulate the
widths of the prefix sums as they are produced. For final sum `s`,
add `m*w(s)` for the suffix. Only the numeric cursor takes predecessors.
At each [limb threshold](#constant-increments) `L`, exactly
`D = max(0,m-L)` of these predecessors reach it. Charge `D` fresh
cells and allow `min(2,D)` temporary cells for simultaneous cursor
versions. A large cursor can have a zero sum, so stop when `L >= m`.

The sum never decreases. Only consecutive sums can coexist, so the
last two widths bound every such pair. Retain the last and allow the
penultimate as temporary space. Missing widths contribute zero because
the caller already covers the seed. A suffix of one contributes one
copy of `w(s)`, and a longer suffix fills both positions. Each prefix
transfer shortens the ordinary spine and each threshold transfer
strictly increases `L`. No transfer depends on enumerating the
compressed links.

#### Summing on return

For a right fold the same visit equation has one resumption per link.
Require the recursive arm to project both children, call itself on the
tail, then return `extendTree result head`. The sole suspension must
save exactly the head. The unary form returns an immediate literal at
the base. The two-argument form returns the other parameter, which must
pass unchanged through the call and be numeric at entry. For example,
passing the head as the next seed would preserve the visit count but
could change both the answer and its representation.

Write `k = p+m` for the full length. Work and span are both `2+2*k`.
The predictor saves the `p` ordinary heads while descending. The first
`m` additions on return all add zero to the seed `x`, so charge
`m*w(x)` and update the last two widths exactly as for a carried sum.
Then replay the saved heads in reverse order. This order matters even
for numeric heads. With a zero seed, `[2^63-1,1,1]` produces one wide
sum and the reversed list produces two. Each replay removes one saved
head, so this part takes exactly `p` visits.

The target pushes a head, then the sole resume tag zero. Let `z` count
leading empty heads. Those frames form a compressed stack of height
`h = 2*z`. The first nonempty head makes an ordinary pair, so its tag
and both fields of every subsequent frame also allocate. All
`b = 2*(k-z)` ordinary links coexist at the base and disappear during
resumption. Charge `b` to both fresh and temporary space. The heads
themselves remain shared with the input. A numeric suffix contributes
entirely to `h` if all earlier heads were empty, and entirely to `b`
otherwise.

Each compressed push increments twice and each pop takes two
predecessors. At threshold `L` the compressed stack therefore costs
`S = max(0,h+1-L) + max(0,h-L)` fresh cells, just as for a stack of
`h` empty frames. At most two consecutive stack numerals coexist.
While any ordinary frames remain, their bottom link shares the final
compressed stack. Popping that link exposes the same numeral. Add
`min(2,S)` to temporary space, independently of the cursor and sum
allowances. Stop when both `L > h` and `L >= m`. For example, a
cursor of `2^62` already reaches the first wide stack threshold while
all cursor predecessors and sums are still immediate.

### Bounded arithmetic loops

The [visit equation](#countdown-equations) must establish one unit
countdown, one tail transfer per non-base visit and no other calls.
Either of the two parameters may be the counter. Require the base to
return the other parameter. Check the actual shared machine loop for
a straight sequence of arithmetic locals ending in a parallel assignment.
This excludes projections that walk a tree, unprojected division pairs
and any intervening calls. The guard is false inside this sequence,
so its slot holds zero.

Write `W = 2^63`. [NativeRange](../self-host/NativeRange.tel) starts
with upper bounds of `W-1` for both parameters. Literals must be
immediate. Addition and multiplication combine upper bounds directly,
truncated at `W` to mean a possibly wide result. Truncated subtraction
is bounded by its left operand, comparisons by one and a projected
remainder modulo a positive immediate literal `m` by `m-1`. Require the
bound `C` of the next accumulator to satisfy `C+1 < W`.

The final bound alone is insufficient. In [Mix](../bench/native/Mix.tel)
the first product can allocate even though the remainder fits. Checking
only the first iteration also fails. Starting at two, the update
`(x*x + 4000000000) % 4294967291` gives 4,000,000,004 in one iteration.
Its square on the next iteration needs a wide numeral.

For immediate numeric arguments `n,x` and positive `n`, generate a second
calculation with initial bounds `n,max(x,C)`. Each local now holds
its numeric upper bound. Test every potentially wide bound before
continuing. If all pass, induction over the locals gives immediate
numeric operands and results throughout the body. The next counter
is one smaller and the next accumulator is at most `C`, restoring both
bounds. By induction over the countdown, every iteration allocates
zero arena cells. The call costs `2+n` debits and the caller pays for
its argument spine as usual. Failed guards use the full recurrence.

To omit the result, walk backwards from the step's final pair.
Demand the exact state and only the representation of the output.
Propagate the latter demand through direct slot reads and decision
arms. A predicate, operation or call argument always requires its
exact operands. Combine the exact reads of both arms before pricing
outer bindings, so even one such use forces the exact value.

For positive `n`, zero can stand in for the final accumulator at an
output-only use. With a nonzero state the pair costs one ordinary
link in either case. With a zero state it compresses by incrementing
the output, which remains immediate by `C+1 < W`. Without that last
check, an output of `W-1` would cause an uncharged allocation. At zero
iterations keep the actual seed, to which the back-edge bound need
not apply. The step forecast returns only the state and charges, so
no substituted value passes to the next record.

### Additive tail loops

Consider a two-parameter loop with immediate countdown `k`, a numeric
accumulator `x`, and a single tail transfer decrementing `k` by one.
The base returns `x`. In the body, start with the accumulator register
and insert a new register for each binary call on a literal argument.
An addition consumes two distinct available registers and inserts
their sum. Require exactly the register passed to the next iteration
to remain. Thus the partial sums partition the accumulator and all
contributions, and the update is exactly `x + S` for a fixed sum `S`.
Reusing a result twice or dropping the old accumulator fails this
check. Recheck the callees after sharing.

For zero iterations return the seed with two debits and zero body
allocation. Otherwise group identical calls by callee and argument.
Multiply each value, debit count and cumulative and retained charges
by its multiplicity. Take the largest temporary allowance. Write
`T,F,R,P` for the combined contributions of the calls in one iteration,
`c` for their number including repetitions and `B` for the limb count
of the final accumulator `x + k*S`. Every intermediate sum is bounded
by this final value since all operands are nonnegative. Exactly `c`
additions combine the `c+1` contributions.

```text
loop debits = 2 + k*(1 + T)
loop fresh  = k*(F + c*B)
retained    = B
temporary   = R + P + c*B
```

The extra debit per iteration is the tail transfer. Only the next
counter and accumulator survive that transfer. The retained allowance
covers the incoming accumulator while the temporary allowance covers
all additions and calls of one iteration. Multiplying the peak by
`k` would charge discarded frames again. The
[native checks](../self-host/BuildCheck.hs) exercise a wide accumulator,
distinct calls and updates that violate the partition condition.

## Independent calls

Consider two successive live invocations in a straight-line region.
Start with the registers read by the second. Walk the intervening
definitions backwards. On reaching a needed definition replace its
register by its operands. By induction this gives the inputs to the
selected slice at each cut. Registers have unique producers. If the
first result is absent at the final cut, the selected definitions can
run before the first invocation in their original relative order. The
remaining definitions stay after the first invocation in their original
order. They cannot define an operand of the moved slice. Purity and
termination justify this permutation. Recompute live sets for the changed
bindings from the unchanged suffix. No choice, previously paired call or
discarded invocation moves across the cut.

The [machine](../self-host/Machine.tel) evaluates the first call
locally. By the slice property, the offered arguments equal the arguments
the second call sees on the serial path. A worker starts with that vector
in fixed slots and a private continuation stack. Induct on the finite
call tree. A successful worker returns the value the local second call
would deliver to its continuation. The owner consumes the result once
or abandons the offer and takes the original edge. It executes
the same enclosing continuations in either case. A joining thread waits
only for a running descendant. This strict order precludes a wait cycle,
including on an error path that drains outstanding children.

### Ordered maps

[Bulk](../self-host/Bulk.tel) takes only a singleton component with
an empty base case and one recursive edge. That edge passes the tail in
place of the input list and every other parameter unchanged. Its live
set permits only the head and invariant parameters as captures. The
matcher checks both arms of every conditional for further recursive
edges or reads of the recursive result. That result must appear exactly
as the tail of the final cons. Removing the call and cons therefore
leaves an element function independent of both the rest of the spine
and every other invocation. An ordinary call inside that function cannot
lead back to this component by the component order.

Induct on the original list. The value is the list of element results
in input order. The gather loop consumes one head per visit, prepending
it to its accumulator. At the phase change the remaining work is the
reversed input. After processing any prefix of this reversed list, the
output accumulator contains the mapped suffix of the original input in
source order. A full group saves four heads and their remaining tail.
Three nested offers surround one local call. Joins are in reverse offer
order, so the four results enter the frame in traversal order. Prepending
them successively preserves the invariant. With fewer than four heads
the loop consumes one per visit. Both phases terminate and the final
accumulator is the required value. This also covers zero heads and
compressed spines because the traversal uses the ordinary projections
and pair constructor.

### Work and span

Staging reads resident operands. The owner still pays for forming
ordinary call arguments and saving and resuming continuations. An
external steal pays the usual function entry. A detached internal
transfer pays the same group header as the local jump and receives
one credit for the extra function entry. Thus total successful logical
debits are invariant. An offer subtracts its credits from the parent's
balance before publication. A successful join returns just the unused
credits. An unused offer returns the entire reservation.

When the root caller switches to serial execution it drains all pending
offers. None of their results has reached a continuation. Their charges,
including nested work, lie in disjoint reservations. The caller refunds
these charges once and disables further offers and retries for this
record. It still has the inputs to evaluate every discarded child. Thus
the final debit is unchanged, and discarded work costs at most one extra
meter budget. If the current frame has already unwound or the allocation
check fails, the runtime instead discards the whole attempt and retries
once. The two recovery paths are mutually exclusive. Scheduling and
the extra worker entry are unmetered.

The forecast takes the serial edge. Its trace nests an opening marker,
the local stretch, a switch, the second stretch and a close. Both calls
reach the common suffix once, including after group resumes. The
[trace interpreter](../self-host/NativeSpan.tel) adds every debit
to work. For span it saves the prefix and then the first stretch's span.
Closing replaces both child spans with their maximum added to the saved
prefix. This gives the critical path of the marked decomposition with
unlimited workers and zero scheduling cost. It assigns each resume to
its own stretch. In practice the owner can execute both resumes. The
pending trace is finite and each node is expanded or consumed once.
Only the selected branch contributes.
For four lanes the three nested switches compute the maximum of the
four child spans. The gather pass, loop headers, scalar remainder and
result assembly stay on the serial path. The forecast prices the actual
lowered loop, including its additional spine and argument construction.

#### Summarizing a complete fork tree

A trace with all forks closed can contribute a single event
`(work, span, forks, depth)`. Add the first three fields to the running
totals and update the peak with the current open depth plus the event's
depth. The pending prefixes, first-child spans and open depth are
unchanged. This is exactly the effect of interpreting the trace inside
any enclosing stretch. In particular, the map's switches still take
the longest lane even when the lanes have different ranks.

Use the [binary sum check](#serial-peak-space) with three additional
requirements. The rank must be an immediate numeral, the two calls
must form a scheduled pair, and each suspension must save just one
field. The first saves the second argument and the second saves the
first result. The ordinary recurrence handles every other case and
always charges the caller's argument tuple.

Let `a,b` be the decrements in execution order, each one or two. For
rank `n`, the rolling window gives the value `V(n)` and internal visit
count `A(n)`. Every internal visit opens a fork. Each child contributes
one transfer and one resume in addition to the work below it. A path
through the fork takes only one such pair. With the two initial debits
for component entry and first visit, the event is

```text
D = max(0,n-1) if min(a,b) = 1, otherwise floor(n/2)
(2 + 4*A(n), 2 + 2*D, A(n), D)
```

The longest path always takes the smaller decrement, giving `D` by
induction. A leaf contributes just two serial debits. To reproduce the
full allocation forecast, advance two more slots from zero at the leaves
using `Q(n) = Q(n-a) + Q(n-b) + limbs(V(n))`. This charges every addition
with its multiplicity. The guard and decrements allocate nothing.

Each internal visit pushes four links in two frames. At the root, the
first tag is zero because the [lowering](../self-host/Machine.tel)
numbers resumes backwards. If `n-b = 0`, both the saved argument and
tag compress, and the first child is a leaf. Otherwise the pushed
stack is an ordinary pair. The second frame always has a nonzero tag,
but its saved link compresses when `V(n-a) = 0`. Consequently every
internal visit below the root inherits an ordinary pair, which prevents
further compression. Popping either an ordinary pair or a short numeral
costs no cells. Subtract the root savings from `4*A(n) + Q(n)`.
Keeping the decrements in execution order matters here. With leaves
returning their rank at input two, swapping decrements one and two
changes the savings from two links to one.

#### Repeating a closed schedule

Use the [additive tail loop check](#additive-tail-loops) with a numeric
seed `x` and an immediate counter `k`. Each contribution must come from
a recognized binary sum with an immediate literal argument. Resolve
these summaries in dependency order and reject added calls after
sharing. This proves that all contributions are numerals independent
of the loop arguments. The existing recurrence handles zero or one
trip and all guard failures.

Run the private recurrence on `(1,x)`. It uses the actual order and
pairing chosen by the scheduler, even when the callees have unequal
spans. The caller already pays for the original argument tuple. The
sample supplies a result `x + S` and a trace that reduces to work
`W`, span `P`, fork count `F` and depth `D`. Entry and the first visit
contribute two serial debits. The remaining work and span include
the tail transfer. Each iteration closes every fork before that
transfer. Induction over the trip count gives the result `x + k*S`
and a single event

```text
(2 + k*(W-2), 2 + k*(P-2), k*F, D)
```

Only the outer report applies the worker allowance to cumulative
allocation. The sample's entry, guard, decrement, tail transfer and
base return allocate no cells. Every call and its argument tuple cost
the same on every trip. Each addition either combines invariant terms
or contains the accumulator exactly once. In a trip starting at `y`,
every sum of the second kind lies between `y` and `y + S`.

When the final result fits in an immediate numeral or `S = 0`, all
trips therefore have the sample's allocation charge. Otherwise keep
the first charge and partition the remaining trips at the successive
limb thresholds `2^63, 2^64, 2^128, 2^192, ...`. For the first
threshold `L > y`, at most `floor((L-1-y)/S)` complete trips fit below
`L`. All changing sums in those trips have the same limb count. Price
the first trip and multiply by the number taken. If none fit, price
one crossing trip on its own. Advance the accumulator by the number
taken times `S` and skip any thresholds already reached. Each group
consumes at least one trip. There is at most one group below each
successive threshold and one crossing trip before advancing past it.

For example, take `x = 2^63 - 8` and update by `(x + 2) + 3`.
The first trip has two immediate sums. The second has one wide sum
and the third has two. Multiplying the first charge by three misses
three cells. Reassociating to `x + (2 + 3)` leaves the same final
value but saves one cell on the third trip. Sampling the existing
recurrence preserves both cases without reconstructing the additions.

### Shared arena

The ordinary allocator runs until the first admitted fork or collection.
Either transition starts shared allocation with the original retry
boundary still live. Between collections each worker owns a disjoint
range of free cells. A claim removes up to 128 consecutive addresses
from the free list, stopping at the first gap. Above the high-water mark
all remaining cells are consecutive. Published values are immutable.
The pool mutex orders allocation claims, publication and completion.
Each of the at most `P - 1` outstanding tasks has one owner. Its slot
remains occupied until the owner joins. Private frames, scratch banks
and task descriptors are outside the value arena.

Every worker drains its descendants before publishing completion. An
empty pending stack on the root caller therefore implies that no task
can access the arena until the caller publishes another offer. At an
allocation in this state, the caller can restore the shared high-water
mark, combine allocation counts and collect with its ordinary frame
maps and helper operands. It pins the original boundary for a possible
retry. A joined result has already entered the ordinary value flow.
Dead worker frames are never traced. The sweep rebuilds the free list
and invalidates every private allocation range before the next offer.

The first offer of a map group can also collect in this quiescent state.
All arguments and peer heads are staged in scratch slots. The helper
passes those values explicitly to the collector along with the boundary.
The usual frame maps cover the remaining serial path. A size probe
uses the idle collector stack and pushes at most one pending child per
visited pair. Its limit is below the arena capacity, even for a shared
input whose unfolding is much larger. Neither the probe nor the
per-target admission history changes a continuation or charges credits.

In a detached group, replacing the outer continuation stack with zero
can compress additional zero fields. This can only decrease allocation.
The runtime counts immediate compressions in the detached routine
conservatively. An ordinary callee, including an extracted map element,
starts with the same empty continuation stack on either path. It cannot
refer to the detached stack and does not need this allowance. If adding
the possible serial cells to
actual usage would exceed capacity, it retries serially. Check this
before each collection, serial finish or acceptance. At a collection
the caller has the serial continuation and its live roots, plus the
boundary. Thus each interval starts with at least the live storage
needed by the corresponding serial execution.

The forecast counts logical fresh allocations. Within an interval each
participating worker reuses its current region across tasks, leaving at
most 127 unused cells. There are at most `min(P, forks + 1)` participants.
With a single job or no forks there is no padding. Sweeping returns
unused tails and holes to the free list before extending the arena.
After discarding charged children, the next allocation forces collection
before their replacements allocate. A whole-record retry also collects
first. Thus the address bound above the staged high-water mark needs
only one padding allowance. Physical cumulative allocations can exceed
the logical forecast when work is discarded.

All tasks quiesce before collection or state publication. An unsuccessful
parallel attempt releases its cells by collecting with the original
boundary and committed state as roots. A single serial retry then has
the ordinary collector and the full meter. The host alone checks the
result, stages the successor state and commits or rolls back the record.
