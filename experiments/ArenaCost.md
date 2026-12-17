# Arena dispatch v1

`arena-dispatch-v1` is an experimental **native forecast** for one step.
Use it to inspect a program, identify which arena limits matter and
compare the predictions with actual execution. The interpreter's
reference and digits reports retain their existing meanings.

~~~sh
newlang arena-cost examples/gcd.surface 0 '(55,34)'
~~~

~~~text
forecast arena-dispatch-v1
dispatch-work 1182
dispatch-cells 36
dispatch-instructions 125
entry-cells 3
fresh-cells 33
capacity-cells 36
bank-words 1
output-bytes 1
~~~

The first argument after the program is the previous state. The second
is the input. For this example the single output digit is 1. The host
adds a newline outside the output byte count. The same step can be
tried with the forecast limits.

~~~sh
printf '%s\n' '(55,34)' | newlang stream examples/gcd.surface --backend arena \
  --cells 36 --bank-words 1 --instructions 125 --output-bytes 1
~~~

## Meaning and units

| Field | Meaning |
|---|---|
| dispatch-work | Structural score in the abstract units defined below |
| dispatch-cells | Upper estimate of peak occupied value cells during dispatch, entry plus fresh |
| dispatch-instructions | Exact dynamic count on the logical path, including halt |
| entry-cells | Upper estimate of occupied value cells at dispatch entry |
| fresh-cells | Upper estimate of cumulative value-cell allocations during dispatch |
| capacity-cells | Conservative value-cell capacity covering seed, input, dispatch and result staging |
| bank-words | Upper estimate in 64-bit words per arithmetic bank, at least one |
| output-bytes | Exact canonical ASCII output length, excluding framing |

All fields use arbitrary-precision natural numbers. Check the supported
range of a host limit before converting to a machine integer. Input byte
count and parser slots depend on the spelling of the seed and record.
Check those separately. A conservative estimate above a limit cannot
establish that a run would fail. For example, collection can recycle
cells many times within a loop.

## Plan and rules

[Preparation](../src/Backend/Arena.hs) selects the same intrinsics and
branch graph as ordinary execution. The [machine](../arena/Backend/Arena/Machine.hs)
assigns reusable slots once. The flat tape and root maps come from that
assignment, and the [forecast](../arena/Backend/Arena/Cost.hs) evaluates
the same scheduled blocks. The only dynamic arguments are the canonical
state and input. The host constructs both exact node counts and the
compressed boundary from §8.2. Their computation is outside dispatch.

Count one instruction for each simple operation. A choice charges its
test, the selected arm and one move. A loop charges entry even for zero
fuel, then its body and one back edge per iteration. A continuing flag
charges a fuel tail, even when that exhausts the fuel. Charge halt once.
Instruction count excludes allocation internals and collection.

Work is one per dynamic instruction plus the fresh cell allowance and
the following extra charges. Let L(n) be zero below 2^63 and the number
of 64-bit limbs otherwise. A root costs L(n) for a numeral or one for
an ordinary pair. Count both edges when traversing shared trees.

* Pair construction allows the result root as fresh cells and adds L(n)
  work for a numeric result. Numeric tail allows the predecessor root
  and adds the original limb count. Ordinary projection allocates nothing.
* For an intrinsic, take the maximum of one, the argument root, the limb
  widths of both operand spine lengths and the result root. Omit the
  result root for multiplication, which can use a double bank. Call
  twice this maximum d, the allowance in 32-bit digits.
* Charge twice the total ordinary right-spine prefixes, plus d² for
  multiplication, 32d² for division or d for the remaining primitives.
  This deliberately prices the general division path even when reuse
  succeeds. Work units cannot be converted to elapsed time.
* Addition to an ordinary left operand allows one new pair per unit of
  the second spine length. Other additions and multiplication allow
  the result root. Subtraction allows a numeric result chain. Division
  allows the compressed result or a pair, quotient and numeric remainder.
  Comparisons allocate nothing. Reused suffixes can make these allowances
  exceed actual allocation.

For entry, count both values, their numeric annotations and all three
boundary roots, including operands hidden by compression. The capacity
forecast takes the maximum of seed construction, input counting with
the old state pinned, and entry plus all dispatch allocations, splitting
the result and counting the next state. Each ordinary node may allocate
its own size annotation. Count both edges of an alias. Scratch covers
the largest dispatch demand, host counts, boundary roots, unsplit
result and output traversal. This includes possible carries while
building the compressed size pair.

## Verification and remaining obligations

The [arena tests](../test/arena/Main.hs) seed the public session from the
logical state, run with the forecast limits and require an instruction
refusal with one fewer instruction. They cover the fixture histories,
wide arithmetic, state sharing, split results and a carry at 2^64.
The [prediction study](PredictionStudy.md) exercises the same rules on
individual operations and compares dispatch allocations against counters.

Forecasting evaluates the logical path to completion. It can take
substantial time and memory, particularly when traversing repeated
references. It has no session cutoff. It neither executes callbacks
nor changes session state.

The work score excludes host handling and collector costs. Value-cell
counts exclude scratch, frames, root maps, metadata and host buffers.
The [management study](ManagementStudy.md) investigates reserved storage,
retained roots and reclamation under a fixed execution profile. A
specification-level cost program also needs a total translation to core,
a versioned report schema, local soundness arguments, and the physical
conversion constants of §15. No interpreter budget or saved predictor
uses this draft.

The [core report experiment](ArenaReport.md) now generates and checks
two portable layouts under a separate draft model name.
