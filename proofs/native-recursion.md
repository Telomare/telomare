# Direct recursion and native resource bounds

This is an informal argument for the plans produced by the self-hosted
[compiler](../self-host/BuildMain.surface). It assumes the source verifier,
the lowering rules below and the x86-64 runtime implement their contracts.
An arbitrary native reply from a compiler supplied by the user still
requires trust.

## Where termination comes from

[Verify](../self-host/Verify.surface) constructs a `Certified` value only
after checking the specialized program. If specialization retries, the
result contains the new program and its own order assignment.
[Machine](../self-host/Machine.surface) groups the instances before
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

At each member label the environment binds its actual arguments. At a
resume label slot zero contains the result and the remaining slots
restore the environment saved at that site. The stack represents the
pending suffixes from innermost to outermost.

* A local binding extends the environment. A branch runs its predicate
  once and enters the selected arm. A branch with a shared suffix can
  save that suffix just as a call can.
* A tail call replaces the arguments and keeps the pending suffixes.
  A non-tail call saves its suffix and environment first. The callee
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

### Fixed frames and parallel assignment

[RuntimeBlock](../self-host/RuntimeBlock.surface) records the two operands
of a known pair under its unique register. Replacing a projection by the
corresponding operand preserves its value, including when the pair
compresses into a numeral. Copies point directly to the resolved operand.
Each branch inherits the facts available at its entry. Branch-local facts
cannot reach a sibling or the join. The backward liveness pass retains
the pair itself whenever another consumer still needs it. This happens
after verification and before constructing the native plan.

At entry to a single-label group the incoming argument list has length
equal to the arity. Any compressed suffix is therefore an immediate.
Unpacking it into consecutive frame slots needs no fresh cells. The
boundary is different. It contains arbitrary trees and wide sizes, so
the predictor prices the four projections explicitly.

A back edge reads every argument from the old frame before installing
the next frame. Unchanged slots can stay in place. For up to four
changed operands already in slots or small immediates, the emitter
loads all sources into volatile registers before any store. This
sequence contains no call or collection. Otherwise the emitter stages
all results above the current frame. Each completed result joins the
traced prefix before the next operand can allocate. The final copies
make no calls. Both paths implement simultaneous assignment, even for
permutations and repeated sources.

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

[NativeCost](../self-host/NativeCost.surface) translates the same
[plan](../self-host/MachineCode.surface) that goes to the emitter. A
described computation yields `(value, (debits, fresh))`. Composition
passes on the value and adds both counters. Branches add the predicate
and the selected arm. A call invokes the translated definition.
On a transfer the accumulator describes the work through the current
state, including the next header debit on a restart. The induction above
applies unchanged after projecting away the counters.

The meter charges one per emitted function entry and one per recursive
header visit. Fixed slots are direct reads. In a group with a dynamic
environment, an argument read at index `i` with `d` local bindings skips
`max(0, i-d)` incoming links. Skips of at least two debit their full
length. The [emitter](../self-host/X86.surface) and recurrence share
`skipDebit`. The predictor's own instructions and allocations are excluded.

The fresh-cell rules follow the [arena representation](../runtime/c/newlang_arena.c).

* A newly constructed ordinary pair costs one cell. A compressed
  numeral below `2^63` costs zero, otherwise count its 64-bit limbs.
  A literal pays for each wide doubling and increment of its prefixes.
  The tail of an ordinary pair shares storage. A numeral predecessor
  can allocate the limbs of its result.
* Local reads and fixed frame transfers allocate nothing beyond the cost
  of computing their operands. The predictor can construct a list for
  those transfers without charging the target for it. Escaping environments require at most
  one pair per local and an extra pair for a rebuilt state. Environment
  spines have statically bounded length and stacks are empty or contain
  ordinary frames. Neither can turn into a wide numeral by compression.
* Binary arithmetic receives operands directly. Charge a numeric
  result's limbs, allowing overcounts for reused suffixes. Addition onto
  an ordinary tree allocates one pair per element of the right operand's
  spine. Division can allocate the quotient, remainder and outer pair.
  A call with an actual argument tuple also pays to construct that tuple.

For the live-cell bound add fresh allocation to an upper bound on the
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
