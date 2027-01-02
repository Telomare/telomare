# Running and hosting programs

## Terminal applications

```sh
telomare run examples/tictactoe.tel
```

The board and first prompt appear immediately. Enter a square number,
0 for a new game or q to quit. The host uses a single portable session
with state initially zero.

To write a [text application](../examples/hello.tel), import the
bundled [Terminal module](../lib/Terminal.tel).

```haskell
import Terminal
wire Output = List Action

greet s Start = (s, [Prompt "Your name? "])
greet s (Line name) = (s, [Print (append "Hello, " (append name "!\n")), Exit 0])
greet s Quit = (s, [Exit 0])

step = terminal greet
```

`terminal` wraps a function from the current raw state and an input
event to the next state and a list of actions. It handles the wire
encoding. The host sends `Start` once, then `Line text` for each UTF-8
line, preserving whitespace and empty lines. At EOF it sends `Quit`
once and finishes. The application decides what words like "quit" mean.

`Print text` and `Prompt text` write the supplied text in order, with
no added newline. The host flushes before waiting for input. `Exit n`
stops immediately with status 0–255, skipping any remaining actions.

For numeric menus like tic-tac-toe, the host also recognizes
`data Input = Start | Play Nat | Quit | BadInput` with the same actions.
The single numeric constructor can have any name. The host skips blank
lines, trims surrounding whitespace, and sends `Quit` for q, Q, quit or
exit. Other nonnumeric input becomes `BadInput`. As with generated
[bindings](#host-bindings-haskell-and-c), the declared constructor order
determines the wire tags.

## Choosing a compiler

Every command asks a compiler written in Telomare. The CLI takes the first of

1. `--compiler PATH`, a trusted native compiler, or `--compiler embedded`,
   which interprets the one built into the CLI;
2. `TELOMARE_COMPILER`, with the same values;
3. a native compiler for this version of the CLI, shipped in
   `libexec/telomare` next to its `bin` or built by `telomare bootstrap`;
4. the embedded one.

```sh
telomare bootstrap              # once per version, on x86-64 Linux
telomare bootstrap -o compiler  # or keep the compiler somewhere else
```

The native compiler is about 50 times faster. A small program takes 0.07
seconds to check instead of 3. On x86-64 Linux the CLI prints a reminder when
it has to interpret. `telomare bootstrap` runs the embedded compiler on its
own sources, which takes about eight minutes and 7 GB of memory. The result goes to
`~/.cache/telomare`, or `XDG_CACHE_HOME`. Older versions stay there until you
delete them.

All of them give the same answers. Machine code runs on the host unchecked,
so only name compilers you trust. `--compiler-cells N` limits the
memory of a native compiler. The default is the largest arena there is, 268
million cells or about 5 GB. It takes that memory only when it needs it.

## Raw value streams

`telomare stream App.tel` compiles and links a temporary native step and
runs it in the foreground. Use `build` for repeated runs or a matching
forecast. The host reads one tree per line and flushes each reply.
Numerals, lists, right-associated tuples and quoted text are accepted.
A numeral `n` represents a list of `n` zeroes. Shared encodings can print
differently from their input spelling.

Both the CLI and standalone hosts accept these options.

| Option | Default | Scope |
| --- | ---: | --- |
| `--state` | 0 | Initial raw tree |
| `--jobs` | 1 | Workers including the caller, up to 64 |
| `--parallel-stats` | off | Per-record counters on stderr |
| `--cells` | 65536 | Arena capacity |
| `--stack` | twice `--cells` | 64-bit words of pending calls per worker |
| `--bank-words` | 256 | 64-bit words per arithmetic scratch bank |
| `--input-bytes` | 1048576 | UTF-8 bytes per input |
| `--parse-slots` | 65536 | Pending values and delimiters |
| `--output-bytes` | 1048576 | ASCII bytes per output |
| `--instructions` | 2000000 | Logical debits per step |

A resource refusal identifies the input line on stderr and preserves the
last committed state. Processing continues and the final status is nonzero.
Invalid syntax ends the stream. A forecast has its own independent limits.

## Native compilation

On x86-64 Linux, compile the [counter](../examples/counter.tel) to a
standalone executable. It reads the same three records and prints
`2`, `5` and `10` on successive lines.

```sh
work=$(mktemp -d)
telomare compile examples/counter.tel -o "$work/counter"
printf '2\n3\n5\n' | "$work/counter"
```

The result is an executable by default, an object with `--emit obj` or a
forecast with `--emit native-time`, `--emit native-cost` or `--emit native-span`.
`--max-size BYTES` [limits the size](optimizer.md#limiting-the-size) of the code.

The self-hosted [x86-64 emitter](../self-host/X86.tel) shares named machine
definitions, including recursive groups. After verification, recursive
calls jump directly to the group header. The host still supplies the
boundary sizes. There is no rank calculation or fuel countdown in the
loop. The instruction budget charges function entries and each visit
to a recursive group header, including resumes. Parameters, restored
captures and locals are direct frame reads without a skip charge.
Rebuild forecasts alongside steps when upgrading. The compact
[continuation stack](../proofs/native-recursion.md#fixed-frames-and-parallel-assignment) can change
both cell counts and instruction debits.
The collector uses [per-call root maps](../proofs/native-recursion.md#roots-in-an-active-frame)
to release dead values in active and suspended frames. Earlier collection
can let a step fit a smaller arena than its conservative forecast.
To inspect the generated instructions, run `objdump -dr` on the emitted object.

The native host reuses logical node counts for immutable pairs across
steps. Each occurrence of a shared subtree contributes its full size.
A positive count below 2^63 fits directly in the existing memo table
and stays valid until the pair is reclaimed or formatting borrows its
entry. The formatter tags byte lengths to distinguish them from counts.
Larger counts refer to arena cells and expire when traversal marks are
cleared. Sweeping clears a dead pair's entry before address reuse.
This adds no arena cells or roots.

Serial streams can also reclaim cells incrementally at commit.
The host counts physical references from the committed state and its
size annotation. It retains the next roots before dropping the old
ones. Only the first incoming reference activates a cell's children,
and only the last release can free them. This works because arena
values form immutable acyclic graphs. Temporary allocations need no
reference updates during execution. They fill runs of free cells, and
the runtime records each run it starts, so the commit can find them.

The host builds this optional index after a full commit with at least
256 live cells, provided the garbage count is at most the live count
and the highest block in use lies within the indexed range. That range
covers twice the live count and up to three more blocks, capped at the
arena capacity. The index uses four bytes per address in it, plus one
sentinel slot. The allocation can persist across smaller states. A step can use it if it allocates
at most as many cells as the previous state retained and stays within
the indexed range. A collection during the step invalidates the index.
Parallel sessions, rollback, unavailable index memory and steps outside
these bounds use the full collector.

Rebuild standalone executables or relink C hosts to pick up the change.
Existing state and forecast formats are unchanged.

When linking an object into a C host, use the matching
[arena runtime](../runtime/c/newlang_arena.c), link with `-pthread` and pass the address of
the exported `<name>_native_prog` directly to `nl_session_open_native`.
The entry starts a contiguous table of descriptors. Keep that table
alive for the session. Copying just the first descriptor loses the
other functions. The new `body_count` field uses four previously zero
padding bytes. Existing single-function objects still work. Handwritten
C initializers should use designated fields and set `body_count` to zero
for a single function.

Objects from the current compiler use a
[register convention](native-backend.md#the-register-convention)
of their own and need the entry points in the matching runtime. An older
runtime fails to link with them, while the current one still runs older
objects. Always go through the descriptor. C can't call `<name>_dispatch`
itself.

### Automatic parallelism within a record

The self-hosted native compiler identifies independent calls. Run the
generated executable with `--jobs P` to let other workers take the second
call while the current worker evaluates the first. The default is one.
The limit is 64 including the caller. No source annotations are needed.
The host processes records in order, so this also works for stateful
steps. The separate `telomare stream --jobs` option distributes whole
records and has its own independence requirements.

The compiler also recognizes ordered list maps whose element function
calls another routine. Any number of elements can then run at once. A task
starts after every 4,000 debits of work, so elements much shorter than that
gain little. With elements of `d` debits each, about `1 + d/4000` run at once.
If yours are shorter, map over groups of them. For example, compile
[`MapCalls.tel`](../bench/native/MapCalls.tel) and run it on
`100000` with `--jobs 4 --parallel-stats`. The eight results stay in
source order regardless of which worker finishes first. The compiler
needs no special name for the map function.

```sh
work=$(mktemp -d)
telomare compile bench/native/Fib.tel -o "$work/fib"
printf '25\n' | "$work/fib" --jobs 4 --cells 1000000 --parallel-stats
telomare compile bench/native/Fib.tel --emit native-span -o "$work/span"
printf '25\n' | "$work/span" --jobs 4 --instructions 500
```

The step prints `75025`. The forecast for the same input prints
`[485571, 51, 121392, 24, 999302, 48, 1]`. The last field is zero, so it
prints [as a list](#forecasting-a-native-step).
All participants share the configured cell arena. Each has its own
thread stack, native frames and arithmetic banks outside that limit, and
its own continuation stack of up to `--stack` words. Memory for that
stack is only used as far as calls go.
The instruction meter decides what runs in parallel. After every 4,000
debits of its own work, a task turns its oldest waiting call into a new
task. Debits depend only on the program and its input, so the same tasks
exist on every run with two or more workers. Threads only decide who runs
each one and when. A record that costs less than 4,000 debits stays on one
worker.
Every task collects its own cells while the others keep running. A task
that runs out of space waits until all of them have collected. Several
tasks hold more live cells at once than one worker would. If less than an
eighth of the arena is free after that, the caller finishes from the
current frame with one worker. It keeps the results of finished tasks and
drops the others. If space runs out again it drops the results too, so the
record still succeeds whenever it would serially. More `--cells` avoid
this. The host
retries the whole record once serially when recovery in place is unsafe,
for example when a worker reaches the instruction limit.
Only the host commits. **Allow up to two instruction budgets
per record** when planning physical work with multiple workers. The logical meter excludes
scheduling, worker entry overhead, collection and I/O. Use one worker
when a single attempt is required. Workers share one tally of their debits,
so an attempt can pass its budget by at most 4,000 debits for each task
that has started and not finished.

`--parallel-stats` prints tasks, steals, peak participants including
the caller and the final meter debits on stderr. A steal is a task that
ran on another worker. `collections` counts
collections by every task that was joined. `serial_finishes` records
a switch to one worker within a record. `retries` counts whole-record
restarts. `attempt_debits` counts discarded work in either recovery path.
`attempt_cells` counts cumulative allocations in the parallel attempt,
including the prefix before the first task. It can exceed
`--cells` when storage is reused. The number of tasks is the same on every
run unless space runs short. Steals vary.
See the [measurements](../bench/native/EXPERIMENTS.md#parallel-records).

C hosts can call `nl_session_set_jobs` once after opening a native session
and read `nl_session_parallel_stats` after a step. Rebuild the runtime
when linking new objects. Recompile C hosts against the updated
`nl_parallel_stats` and `nl_limits` definitions. A zero in the new `stack`
field selects the default. Objects that call `nl_x86_offer` still link
and run serially. Rebuild objects that call `nl_x86_fork`, which no longer
exists.

### Predicting instruction debits

`--emit native-time` produces a program that prints one number per record,
the exact instruction meter debit for a successful native dispatch.
Build the step and its predictor from identical sources with the same
compiler. Start both at the same state and supply the same inputs.

```sh
work=$(mktemp -d)
telomare compile bench/native/Fib.tel -o "$work/fib"
telomare compile bench/native/Fib.tel --emit native-time -o "$work/time"
echo 24 | "$work/time" --instructions 26
echo 24 | "$work/fib" --instructions 300099
```

`time` prints `300099` and `fib` prints `46368`. The predictor spends
26 debits computing the cost of a step that spends 300,099. It solves
a [recurrence](../proofs/native-recursion.md#countdown-equations) over
the argument instead of visiting every recursive call. See the
[benchmark instructions](../bench/native/EXPERIMENTS.md#instruction-prediction)
to measure both costs.

The predictor works backwards from the next state and the cost of the
step. It can skip computing a call's value when only the printed output
needs it. For example, try changing the last line of `Fib.tel` to

```haskell
step (_, (s,i)) = let n = readNat 0 i in (s, fib n + fib (n+1))
```

At input 12 the predictor spends 28 debits to predict 2,437. It counts
each call once, even if a worker runs it. Binding one result and using
it twice only incurs the cost of one call.

The compiler looks for a parameter that determines the recursive
schedule. Other arguments may change. For a numeric countdown, each self-call
must subtract a positive constant no larger than the stopping threshold.
One recursive call gives a closed formula. Multiple calls use a rolling
table when every decrement is at most 16.

A list tail shortens the right spine by one, so it uses the same rule.
A [full tree walk](../proofs/native-recursion.md#structural-recursion)
that visits both children of each pair exactly once can use the node
count the host already supplies for the state or input. For example,

```sh
telomare compile bench/native/Tree.tel --emit native-time -o "$work/tree-time"
telomare compile examples/surface/Length.tel --emit native-time -o "$work/length-time"
printf '8\n[7]\n[1,2,2]\n' | "$work/tree-time" --instructions 1
printf '8\n[7]\n[1,2,2]\n' | "$work/length-time" --instructions 1
```

All three inputs contain eight pairs. Tree now returns the host size
directly, so the step costs one debit on each input. A verified
[weighted count](../proofs/native-recursion.md#reusing-a-boundary-size)
can use the same optimization for state, input and pairs built from
operands of known size. For example, [EditedTree](../bench/native/EditedTree.tel)
weighs the updated state without traversing it. A pair with an unknown
child still requires traversal. Rebuild steps and forecasts together.
Existing checkpoints remain valid.
Their right spines have lengths 8, 1 and 3, so Length costs 11, 4 and 6.
Each prediction spends one debit. Finding a list's length can still
require scanning its spine, and an intermediate tree may need a fresh
node count.

The predictor can also reuse [cost equations inside loops](../proofs/native-recursion.md#nested-calls).
In [FibBatches](../bench/native/FibBatches.tel), every batch calls
`fib 18` twice. The predictor computes that call's cost once, charges
it twice per batch and skips it entirely for zero batches.

```sh
telomare compile bench/native/FibBatches.tel --emit native-time -o "$work/batches-time"
printf '0\n1\n10\n' | "$work/batches-time" --instructions 21
```

This prints `3`, `33448` and `334453`. A parameter passed unchanged
through every recursive call can supply an inner cost, even if it
changes between records. For a loop that removes one link at a time,
the predictor can sum costs that depend on the current argument, head
or tail. For example, mapping `length` over lists can require a
different charge for each element.

If a call supplies the next state, controls a branch that affects cost,
or supplies a later countdown, the predictor may need its actual value.
For a countdown or list traversal that adds a fixed positive immediate
literal `c` at each step, the predictor can compute the exact value as
`seed + count*c`. This also works when each addition runs on return
from the recursive call. For a [sum of list heads](../proofs/native-recursion.md#summing-list-heads),
the predictor can carry the exact sum across records after visiting
only the ordinary links. When it lacks a suitable summary it follows the
ordinary native recurrence. This can cost more than execution.
Other calls in the same step can still take the shortcut.

The meter counts function entries and loop visits, including resumes.
Arithmetic on large numbers can still be expensive. A successful prediction
does not ensure that the step has enough cells, scratch space or time.
For cell bounds, use the full forecast below.

### Forecasting a native step

`telomare build App.tel` emits `App.step` and `App.cost` together. If compiling
separately, use the same compiler and sources for both compilations. On x86-64
Linux, try this from the repository root.

```sh
work=$(mktemp -d)
source=examples/surface/SumList.tel
telomare compile "$source" -o "$work/sum"
telomare compile "$source" --emit native-cost -o "$work/cost"
printf '[1,2,3]\n' | "$work/cost"
printf '[1,2,3]\n' | "$work/sum" --instructions 6 --cells 5
```

The forecast prints `[6, 0, 5]`, which means `(6, 0, 5, 0)`, and the step
prints `6`. The four fields describe a successful dispatch of the **step**.

* The first is the exact debit to the arena instruction meter. It counts
  neither individual CPU instructions nor time spent inside helpers.
* The second bounds the 64-bit words that pending calls take on the
  continuation stack. Pass it as `--stack`, or 1 if it is zero. It holds
  for every worker, however many there are. The full recurrence gives the
  exact number. A closed formula can be slightly higher.
* The third bounds live arena value cells during dispatch, including
  inherited values. Pending calls take no cells. The fourth bounds cumulative fresh cells for the
  logical step. Discarded speculative work can increase physical
  allocations. The runtime reclaims those cells before allocating
  replacements.
  The forecast can overcount sharing and reused arithmetic results.
  When the last field is zero the value printer can show the others
  as a list, for example `[1, 0, 1]` for `(1, 0, 1, 0)`.

By default, the inherited reserve charges a shared subtree once per occurrence.
The runtime computes the count once per distinct cell during a walk
and reuses it on each incoming edge. This keeps the bound valid if
the step resumes from a printed checkpoint with sharing expanded.
The reported reserve can exceed the physical arena by a large factor.
The predictor's instruction meter excludes time in this runtime walk.

This experimental [calculation](../proofs/native-recursion.md) runs a
separate program with its own resource limits. It can cost more than the
step. It excludes input staging, result splitting, output, arithmetic
scratch storage and host memory. A cell forecast alone cannot guarantee
that a whole record will fit `--cells`.

Use identical initial states, inputs and `--jobs` settings. Each successful forecast advances
its own state as if the step succeeded. If execution refuses a record,
resume forecasting from the actual committed state before continuing.

For an uninterrupted stream, pass `--stream-reserve` to a standalone
`.cost`, `.native-cost` or `.native-span` executable. Build the step and
forecast together or use the same compiler, source and library bundle.
The first record uses the ordinary reserve. From then on the runtime
counts each ordinary pair still reachable from the committed state
once. It charges wide numerals at each incoming edge, since a numeric
shortcut can change how the limbs are shared.

The compiler also bounds what the preceding step could have kept,
following the successor through bindings and both arms of decisions.
The smaller bound applies to the old payload. Input, size annotations
and new work receive their full charges. Only the reserve field changes.

**Restart both programs together when reloading a checkpoint.**
Printing and parsing a tree can expand shared cells. Continuing an old
forecast against that newly expanded state could underestimate space.
Start a fresh predictor with the same `--state` as the restarted step,
or leave the option off if checkpoints can be reloaded independently.
If a record fails, both streams must skip it or both must retry it.
See the [duplication example](../bench/native/EXPERIMENTS.md#measuring-the-inherited-reserve-on-a-shared-tree).

For [Fibonacci](../bench/native/Fib.tel), the forecast counts pending
calls along the deepest path. Try running the step within those limits.

```sh
telomare compile bench/native/Fib.tel -o "$work/fib"
telomare compile bench/native/Fib.tel --emit native-cost -o "$work/fib-cost"
echo 24 | "$work/fib-cost" --state 42 --jobs 1 --instructions 64
echo 24 | "$work/fib" --state 42 --jobs 1 --instructions 300099 --cells 4 --stack 46
```

The forecast prints `(300099, 46, 4, 1)`. The step prints `46368`. With
`--stack 45` it is refused with `StackExhausted`. Fibonacci's sums here
need no cells, so the forecast is the same for several workers. In
general the two branches of a fork can overlap, so with several workers
the reserve covers all fresh cells plus the inherited ones. **Use the
single-worker reserve only for serial execution.** Several workers need up to
`--jobs` times the stack words in total, each on its own stack.

The [binary sum shortcut](../proofs/native-recursion.md#serial-peak-space)
computes the value alongside the cost. The step can use that value in
arithmetic, in a pair, as another call's argument or as the next state.
Binding a result and reading it twice incurs one call. Two successive
calls keep both results but can reuse the stack. At input 18 and state
42, replacing `fib n` with `1 + fib n` keeps the forecast at 34 words and 4
cells. Computing `fib n + fib (n+1)` needs 36 words and 4 cells.

The same shortcut works [inside another function](../proofs/native-recursion.md#summaries-inside-the-recurrence).
For example, [MapFib](../bench/native/MapFib.tel) maps Fibonacci over
four consecutive numbers. The predictor follows the map's loop and
uses a separate Fibonacci calculation for each element.

```sh
telomare compile bench/native/MapFib.tel -o "$work/map"
telomare compile bench/native/MapFib.tel --emit native-cost -o "$work/map-cost"
echo 24 | "$work/map-cost" --state 42 --jobs 1 --instructions 900
echo 24 | "$work/map" --state 42 --jobs 1 --instructions 2842595 --cells 12 --stack 58
```

The forecast prints `(2842595, 58, 12, 9)`. The step prints
`[46368, 75025, 121393, 196418]`. The loop keeps a few stack words per
element until it reaches the end of the list, and then runs the last
element first. The peak is at the deepest call plus the frames still
waiting, with one worker or several. A map over a long list therefore
needs stack in proportion to its length, like any other recursive function.
A map with one captured value takes about three words per element. The
default stack suffices unless the list fills two thirds of the arena.

In [MapCalls](../bench/native/MapCalls.tel), each of eight lanes adds
one to its own seed on every iteration. Try a trillion iterations
per lane with a budget of 4,000 debits for each predictor.

```sh
for mode in native-cost native-span; do
  telomare compile bench/native/MapCalls.tel --emit "$mode" -o "$work/$mode"
  echo 1000000000000 | "$work/$mode" --state 42 --jobs 4 --instructions 4000
done
```

The cost forecast prints `(8000000000043, 24, 20, 17)`. The span forecast
prints `(8000000000043, 1000000000020, 8, 8, 73736, 24, 20, 17)`. All eight
lanes can run at once, so the span is that of a single lane. For [constant increments](../proofs/native-recursion.md#constant-increments)
the predictor counts how many arithmetic results need each extra
64-bit limb. Here every result fits in an immediate numeral.

For a tail loop that adds the same calls to a running sum, the
predictor can price one iteration and reuse it. For example,
[FibBatches](../bench/native/FibBatches.tel) adds two calls of `fib 18`
per iteration.

```sh
telomare compile bench/native/FibBatches.tel --emit native-cost -o "$work/batch-cost"
printf '1\n48\n' | "$work/batch-cost" --state 42 --jobs 1 --instructions 60
```

This prints `(33448, 34, 4, 1)` and `(1605363, 34, 4, 1)`. Both
accumulators fit in immediate numerals. Wider sums can increase the
reserve. The [loop rule](../proofs/native-recursion.md#additive-tail-loops)
requires constant call arguments and one use of each contribution.

For [Mix](../bench/native/Mix.tel), the predictor can skip a trillion
modular updates. The step returns its original state, so the predictor
only needs to know how much space the output takes.

```sh
telomare compile bench/native/Mix.tel --emit native-cost -o "$work/mix-cost"
echo 1000000000000 | "$work/mix-cost" --state 42 --jobs 1 --instructions 100
```

This prints `(1000000000003, 0, 4, 1)`. A [range check](../proofs/native-recursion.md#bounded-arithmetic-loops)
proves the product, sum and remainder all fit in immediate numerals.
The predictor still charges for packaging the result. With a large enough
seed the product can allocate before the remainder shrinks it. The predictor then follows the loop, which may
require a larger prediction budget. It also follows the loop if the
result supplies state, a predicate or further arithmetic.

For a [conditional](../proofs/native-recursion.md#conditional-reports),
the predictor evaluates the predicate once and prices only the selected
arm. The other arm can contain a call that needs the full recurrence.
For example, changing the output to `if n < 2 then 0 else fib n` keeps
the forecast at 34 words and 4 cells for input 18. At input zero the step pays just
one instruction debit.

The predictor also recognizes [list length and tree counts](../proofs/native-recursion.md#space-for-structural-counts).
Try three inputs with eight nodes each.

```sh
telomare compile examples/surface/Length.tel --emit native-cost -o "$work/length-cost"
telomare compile bench/native/Subtree.tel --emit native-cost -o "$work/tree-cost"
for run in length-cost tree-cost; do
  printf '8\n[7]\n[1,2,2]\n' | "$work/$run" --state 42 --jobs 1 --instructions 34
done
```

Length follows only the right spine and predicts 11, 4 and 6 debits.
Subtree selects a projected child for a two-node command, the checkpoint
for zero and the input otherwise. The projection keeps the traversal.
It predicts 35 debits for each input, and 3, 4 and 7 stack words. In
the numeral `8` every left child is empty. Consecutive frames that save
only zeros [share one word](../proofs/native-recursion.md#the-continuation-stack),
so counting a numeral of any size takes 3 words. The list `[1,2,2]` saves
nonempty children along its path. Walking the input and measuring
inherited values can still take time, even with a small instruction debit.

### Reading the parallel forecast

`--emit native-span` follows the same serial execution and prints
`(work, span, forks, depth, tail, stack, reserve, fresh)`.

* **Work** is the exact logical instruction debit. **Span** adds serial
  stretches and takes the longer child of each independent pair. The
  ratio work/span measures ideal parallelism in these units. It ignores
  finite workers, grain thresholds, memory traffic and retries.
* **Forks** counts independent pairs on the executed path, including
  pairs the runtime may leave serial. **Depth** is the maximum number
  of nested pairs.
* **Tail** bounds fresh address space above the staged arena high-water
  mark if nothing is collected. Each task can leave part of a block of
  8,192 cells unused. There are at most `n = min(forks, work / 4000)`
  tasks, so it adds `8191 * (n + 1)` cells to **fresh** when `n > 0` and
  the forecast executable runs with `--jobs` above 1. This is a loose
  bound for long steps. Tasks collect while they run, so a step needs far
  fewer cells than this. The last three fields give the stack words and
  the live and cumulative cell bounds. The cells can differ from
  `native-cost` when it uses a shortcut. Tail and reserve describe
  different quantities and overlap in fresh cells.

For [binary sums](../proofs/native-recursion.md#summarizing-a-complete-fork-tree)
like the one in [Fib.tel](../bench/native/Fib.tel), the forecast can
compute an entire call tree's contribution in one pass over the ranks
from zero to the argument. This also works [inside a map](../bench/native/EXPERIMENTS.md#predicting-parallelism-inside-a-map).

For a [dynamically selected tree](../bench/native/Subtree.tel), the predictor measures
height as well as size. A balanced tree of 1,023 pairs and the numeral
`1023` both cost 4,095 debits and expose 1,023 forks. Their spans are
23 and 2,049. The predictor handles each numeric subtree as a chain of
known length, even [inside an ordinary pair](../bench/native/EXPERIMENTS.md#predicting-tree-shapes).

For [list lengths](../bench/native/EXPERIMENTS.md#predicting-list-lengths),
the predictor measures the right spine. A numeral represents a list
of empty trees, so a trillion links can fit in one input word.

```sh
work=$(mktemp -d)
for src in examples/surface/Length.tel bench/native/TailLength.tel; do
  telomare compile "$src" --emit native-span -o "$work/span"
  echo 1000000000000 | "$work/span" --state 42 --jobs 4 --instructions 300
done
```

Both print `(1000000000003, 1000000000003, 0, 0, 1, 0, 4, 1)`.
The compiler moves the increment into a tail loop in the first program.
The second already carries its accumulator explicitly.

[SumList](../bench/native/EXPERIMENTS.md#predicting-list-sums) also makes
one tail call per link. For `(7,1000000000000)` it adds seven once
and zero a trillion times. With the same settings, its span forecast
prints `(1000000000004, 1000000000004, 0, 0, 1, 0, 5, 1)`. The predictor
skips the run of zeros even when the sum needs wide arithmetic.

With a [right fold](../bench/native/EXPERIMENTS.md#predicting-right-folds),
each link adds a resume that saves the head. A nonzero head takes two
stack words and a run of zero heads takes one. For example,
`foldr (flip extendTree) emptyTree (forest i)` needs one word on
`1000000000000` and three on `(7,1000000000000)`. Both forecasts fit the
300-debit predictor budget.

When an additive loop repeats the same calls, the forecast can reuse
one iteration's schedule. For example, [FibBatches](../bench/native/FibBatches.tel)
calls `fib 18` twice per trip and adds both results to its accumulator.
The following command forecasts a trillion trips.

```sh
work=$(mktemp -d)
telomare compile bench/native/FibBatches.tel --emit native-span -o "$work/span"
printf '1000000000000\n' | "$work/span" --state 42 --jobs 4 --instructions 1000
```

Each batch adds 33,445 to work and 37 to span. Depth stays at 18
because each pair joins before the next batch starts. If an accumulator
grows into a wider numeral, the predictor can take extra samples to
[account for the change in allocation](../proofs/native-recursion.md#repeating-a-closed-schedule).

Other code still builds a trace that can require much more space than
the step. Give the forecast its own limits. A zero final field can cause
list printing. See the [resource argument](../proofs/native-recursion.md#independent-calls).

## Host bindings (Haskell and C)

An ordinary `.tel` module can double as its own host interface schema by
defining `Input` and `Output` as data declarations or wire aliases such as
`wire Output = List Action`. Bindings support `Nat`, `Bool`, `Char`, `Text`,
`Fix List` for arbitrary host trees, lists, pairs and monomorphic data. Only types reachable from
`Input` and `Output` appear in the generated API. The host validates
Unicode scalar values and marshals text as UTF-8.

The [game](../examples/tictactoe.tel) implements `decodeInput` and
`encodeAction` at its raw boundary. Generated bindings use the stable
tag-and-field-list format described in section 9.3 of the spec. Internal
data uses the structural representation, so keep these adapters explicit.

```sh
work=$(mktemp -d)
telomare bindgen examples/tictactoe.tel --lang haskell -o "$work" --name TicTacToe
telomare bindgen examples/tictactoe.tel --lang c -o "$work" --name tictactoe
```

[Bindgen.Haskell](../runtime/hs/Bindgen/Haskell.hs) generates native data types,
`Val` codecs and a typed session wrapper over [Runtime.Session](../runtime/hs/Runtime/Session.hs).
`open` takes a verified `Compiled` value. `step` decodes the output before
committing state. The evaluator uses Haskell memory without arena limits.
Run the [Haskell host](../examples/tictactoe-hs/Main.hs) from a Cabal build.

```sh
cabal build lib:telomare
cabal exec --offline -- runghc -package=telomare -i"$work" examples/tictactoe-hs/Main.hs
```

[Bindgen.C](../runtime/hs/Bindgen/C.hs) generates a header and C99 source.
A module with a step also produces a native object to link. The generated code
marshals values directly into arena cells and decodes results into
session-owned storage. Build the [C host](../examples/tictactoe-c/main.c)
with the [C runtime](../runtime/c/newlang_arena.c) and a C99 compiler on your path.

```sh
cp examples/tictactoe-c/main.c "$work/"
cc -std=c99 -pthread -O2 -Iruntime/c "$work/main.c" "$work/tictactoe.c" \
  "$work/tictactoe.native.o" runtime/c/newlang_arena.c -o "$work/tictactoe"
"$work/tictactoe"
```
