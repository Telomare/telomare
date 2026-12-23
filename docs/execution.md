# Running and hosting programs

[Telomare](../README.md) · [Resource bounds](optimization.md) · [Tests and reuse](store.md) · [Compiler internals](compiler.md)

Run commands from the repository root after [building Telomare](../README.md#run-a-terminal-app).
The host keeps the state and supplies exact node counts on each step
([specification](../spec.txt) §8).

| I want to… | Use |
| --- | --- |
| Launch a terminal application | [`run FILE.tel`](#terminal-applications) |
| Run with fixed storage and instruction limits | [`stream` (arena by default)](#arena-backend) |
| Refuse a record before executing it | [`stream --checked`](#checking-arena-budgets-from-the-cli) |
| Process independent records in parallel | [`stream --jobs N`](#multicore-record-processing) |
| Compare a bound against measured work and space | [`stream --backend interpreter`](#interpreter) |
| Produce a standalone x86-64 executable | [`compile`](#native-compilation) |
| Predict the native instruction count | [`compile --emit native-time`](#predicting-instruction-debits) |
| Run independent calls within one record | [Native `--jobs N`](#automatic-parallelism-within-a-record) |
| Measure work and ideal parallelism | [`compile --emit native-span`](#reading-the-parallel-forecast) |
| Embed a step in another program | [Haskell API](#haskell-api) or [generated bindings](#host-bindings-haskell-and-c) |

## Terminal applications

```sh
telomare run examples/tictactoe.tel
```

The board and first prompt appear immediately. Enter a square number,
0 for a new game or q to quit. The host uses a single arena session
with the default limits and state initially zero.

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

## Raw value streams

Use `telomare stream FILE [options]` for scripts, Core files and resource
analysis. This command takes the former raw `run` arguments. Both backends
read one value per line and print one value per successful step.

## Arena backend

Use `--backend arena` to select the default explicitly. Both backends accept
`--state VALUE`. The arena parses the seed under the input and storage
limits and computes its exact size before reading stdin.

    $ printf '1\n2\n3\n' | telomare stream examples/counter.tel --state 5
    6
    8
    11

| Arena option | Default | What it limits |
|---|---:|---|
| `--cells` | 65,536 | Shared storage for state, input, annotations, temporaries and output |
| `--bank-words` | 256 | 64-bit words per arithmetic bank, minimum one |
| `--input-bytes` | 1,048,576 | UTF-8 bytes per input or seed |
| `--parse-slots` | 65,536 | Pending values and delimiters |
| `--output-bytes` | 1,048,576 | ASCII bytes per formatted output |
| `--instructions` | 2,000,000 | Flat instructions per step, including halt |

The arena streams UTF-8 records, accepts LF, CRLF and a final line without
a newline, and skips empty or space/tab-only lines. Delimiters are outside
the byte limits. Leading spaces and tabs on a nonblank line count.
The CLI reader decodes input in chunks and
can return a result while the input stream is still open.
Each session reserves its parser stack once at startup and reuses it
across records. The two arrays hold nine bytes per slot, 576 KiB at
the default limit, excluding array headers.

If a resource limit prevents a step, the arena emits no output for that
record, reports the line and reason on stderr, and continues with the
previous state. The process exits unsuccessfully at EOF if any record
was refused. Syntax, startup and I/O errors stop the process immediately.
The arena commits new state after flushing the output line.

The instruction count excludes host work and collection, and an instruction
can perform multi-word arithmetic. These limits give no elapsed-time or
process-memory guarantee. The interpreter retains its own `--cost`,
`--measure`, `--budget`, `--model` and `--schema` options.

### Checking arena budgets from the CLI

Add `--checked` to `stream` to predict each record before
executing it. Supply all three caps. The first two apply to each step,
and the third applies when opening the session.

```sh
printf '1\n18446744073709551616\n2\n' |
  telomare stream examples/counter.tel --backend arena --checked \
    --max-work 11 --max-space 370 --array-bytes 16777216 --show-demand
```

The counter prints `1` and `3` on stdout. The second record requires 15
work units and 552 logical bytes. The host reports both exceeded limits
on stderr, keeps state 1 and reads the next record. The command exits
with status 1 at EOF because it refused a record.

| Checked option | Default | Meaning |
|---|---:|---|
| `--max-work N` | Required | Dispatch work units per step |
| `--max-space N` | Required | Logical arena payload bytes per step |
| `--array-bytes N` | Required | Combined session array allowance, including prediction storage |
| `--prediction-fuel N` | 2,000,000 | Simulation units per record |
| `--prediction-cells N` | `--cells` | Cells for the staged snapshot and simulation |
| `--prediction-words N` | `--bank-words` | 64-bit words per prediction bank |
| `--show-demand` | Off | Also report successful steps on stderr |

All caps are inclusive. The ordinary arena limits still apply. The host
checks the array allowance before reading the seed. Use `--array-bytes 0`
to request an initialization error showing the required bytes.

A completed [requirements report](#checked-arena-sessions) uses
`arena-requirements-draft1`. If prediction runs out of fuel or scratch
storage, the host skips that record without a budget decision. Output
limits can still fail after admission. Both cases preserve the previous
state.

### Forecasting one arena step

Pass a program, previous state and input to the experimental native
forecaster. It accepts both source and saved step files.

```sh
telomare arena-cost examples/gcd.tel 0 '(55,34)'
```

For this example the step takes 129 flat instructions including halt.
The forecast allows 36 value cells and one 64-bit word per arithmetic
bank. It follows the full logical computation without session limits,
so forecasting itself can be expensive. It never commits a step.

[Arena dispatch v1](arena-cost.md) defines the structural
work score and the separate storage and host fields. This draft does
not provide a portable core cost program, physical guarantees or a
budget decision.

The forecast and checked session predictor share the
[arithmetic charge rules](../src/Backend/Arena/ArithmeticRule.hs) for all six
intrinsics. Each computes operand sizes from its own value representation.
The [checked session API](#checked-arena-sessions) uses native staging
bounds directly without a separate portable arena planner.

### Multicore record processing

Use `--jobs N` to request up to N arena workers, capped at the number
of processors available to the runtime. The default is one.

```sh
printf '(12,18)\n(1000,35)\n' | telomare stream examples/gcd.tel --jobs 4
```

The compiler checks whether the step always returns the original state,
including both arms of a conditional. A step may read the state and its
size. GCD and list sum qualify. The running counter and tree insertion
run serially. The host also stays serial when the check is inconclusive
or `--checked` is enabled. The same rules apply to saved core programs.
Library callers can query `Backend.Arena.preservesState` on a prepared
program.

Workers share compiled code. Each opens its own session with the same
seed and full per-session limits. Budget for N copies of the arena,
parser and arithmetic workspace. The host queues at most 2N records
including work in progress, plus a record being read and one being
emitted. It buffers input up to the input limit plus one character to
detect overflow and buffers each formatted output up to the output limit.
Temporary character lists and runtime overhead also consume memory.

The reader can run ahead while the host flushes outputs and reports
refusals in input order. A fatal syntax error discards later results.
The host never waits for a full batch. Parallelism improves throughput
when records require enough computation to cover buffering and scheduling.
For short records these costs can outweigh the benefit. Each individual
step still runs on one worker.

## Interpreter

Use the interpreter to see [cost reports](optimization.md#cost-reports)
or [compare equivalent steps](optimization.md#proof-directed-optimization).
The host prints predictions and measurements to stderr and outputs to stdout.

```sh
printf '(12, 18)\n(1000, 35)\n' | telomare stream examples/gcd.tel \
  --backend interpreter --cost --measure --model digits
```

| Input | Output | Bound (time, space) | Measured (time, space) |
| --- | ---: | --- | --- |
| `(12, 18)` | 6 | (282, 45) | (251, 33) |
| `(1000, 35)` | 5 | (507, 71) | (401, 53) |

`--cost` reports the bound before each step. `--measure` reports the
actual cost under `--model reference` (default) or `--model digits`.
`--budget N` rejects a step whose time bound exceeds N. Bounds on
[space and allocation](optimization.md#space-and-allocation-limits) and time can
[skip prediction](optimization.md#skipping-prediction-with-a-time-bound)
or [rule out competing plans](optimization.md#skipping-predictors-for-competing-plans).
Mixing interpreter
options and arena limits is an error. Both backends accept `--state VALUE`.
Values include `12`, `(a, b)`, `[a, b, c]` and `"text"`.

## Native compilation

On x86-64 Linux, compile the [counter](../examples/counter.tel) to a
standalone executable. It reads the same three records and prints
`2`, `5` and `10` on successive lines.

```sh
work=$(mktemp -d)
telomare compile examples/counter.tel -o "$work/counter"
printf '2\n3\n5\n' | "$work/counter"
```

For `.tel` input the default compiler is the bundled BuildMain.
It emits an executable by default, an object with `--emit obj` or a
forecast with `--emit native-time`, `--emit native-cost` or `--emit native-span`. Use
[`--compiler PATH`](../self-host/README.md#using-the-cli) to pin a
particular BuildMain executable or saved compiler step. Use `--seed`
to reproduce the previous executable or object build. Diagnostics can
differ between compilers. Recalculate instruction and cell budgets
when switching backends.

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
The collector uses [per-call root maps](self-hosting.md#active-frame-size-and-collection)
to release dead values in active and suspended frames. Earlier collection
can let a step fit a smaller arena than its conservative forecast.
To inspect the generated instructions, run `objdump -dr` on the emitted object.

Saved Core input, `--seed` and `--emit asm` use the Core backend.
Its assembly listing describes that backend's code. Repeated loop
bodies and large private bodies compile to
[separate functions](compiler.md#native-loop-bodies) in the same object.
The compiler reports their count when present. The runtime limits
nesting to 512 active body calls, returning `Exhausted` beyond that depth.
Iterations of the same loop reuse its frame. The per-step instruction
limit covers all functions.

When linking an object into a C host, use the matching
[arena runtime](../runtime/c/newlang_arena.c), link with `-pthread` and pass the address of
the exported `<name>_native_prog` directly to `nl_session_open_native`.
The entry starts a contiguous table of descriptors. Keep that table
alive for the session. Copying just the first descriptor loses the
other functions. The new `body_count` field uses four previously zero
padding bytes. Existing single-function objects still work. Handwritten
C initializers should use designated fields and set `body_count` to zero
for a single function.

### Automatic parallelism within a record

The self-hosted native compiler identifies independent calls. Run the
generated executable with `--jobs P` to let idle workers take the second
call while the current worker evaluates the first. The default is one.
The limit is 64 including the caller. No source annotations are needed.
The host processes records in order, so this also works for stateful
steps. The separate `telomare stream --jobs` option distributes whole
records and has its own independence requirements.

The compiler also recognizes ordered list maps whose element function
calls another routine. A full group of four elements can use up to
three additional workers. For example, compile
[`MapCalls.tel`](../bench/native/MapCalls.tel) and run it on
`100000` with `--jobs 4 --parallel-stats`. The eight results stay in
source order regardless of which worker finishes first. Short groups
run locally. The compiler needs no special name for the map function.

```sh
work=$(mktemp -d)
telomare compile bench/native/Fib.tel -o "$work/fib"
printf '25\n' | "$work/fib" --jobs 4 --cells 1000000 --parallel-stats
telomare compile bench/native/Fib.tel --emit native-span -o "$work/span"
printf '25\n' | "$work/span" --jobs 4 --instructions 500
```

The step prints `75025`. The forecast for the same input prints
`(485571, 51, 121392, 24, 486077, 485570, 485569)`.
All participants share the configured cell arena. Each has its own
thread stack, native frames and arithmetic banks outside that limit.
An offer lends half the remaining instruction credits to the child.
The caller can collect between groups of tasks and reuse the freed
cells. If space runs short during a fork, it can discard pending work,
refund its credits and finish from the current frame with one worker.
Repeated cheap or unclaimed offers slow down further offers to the same
function. Other functions can still use the workers. A large map batch
can trigger collection before it starts or run locally if it appears
too large for the arena.
If recovery in place is unsafe, for example after the caller exhausts
its own instruction slice, the host retries the whole record once
serially. Only the host commits. **Allow up to two instruction budgets
per record** when planning physical work with multiple workers. The logical meter excludes
scheduling, worker entry overhead, collection and I/O. Use one worker
when a single attempt is required.

`--parallel-stats` prints offers, steals, peak participants including
the caller and the final meter debits on stderr. `collections` counts
collections that reopen parallel allocation. `serial_finishes` records
a switch to one worker within a record. `retries` counts whole-record
restarts. `attempt_debits` counts discarded work in either recovery path.
`attempt_cells` counts cumulative allocations through the end of parallel
allocation, including the prefix before the first offer. It can exceed
`--cells` when storage is reused. `batch_offers` and `batch_stolen`
count the subset of offers and steals for map elements. `batch_debits`
counts the work returned directly to the caller by successful map
steals, including work their descendants performed. These counters
describe scheduling activity and can include work before a retry.
Scheduling varies between runs.
See the [measurements](../bench/native/README.md#parallel-records).

C hosts can call `nl_session_set_jobs` once after opening a native session
and read `nl_session_parallel_stats` after a step. Rebuild the runtime
when linking new objects. Recompile C hosts against the updated
`nl_parallel_stats` definition. Objects without offers run serially.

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
[benchmark instructions](../bench/native/README.md#instruction-prediction)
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

All three inputs contain eight pairs, so Tree costs 35 debits each time.
Their right spines have lengths 8, 1 and 3, so Length costs 19, 5 and 9.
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

Use the same compiler and sources for both compilations. On x86-64
Linux, try this from the repository root.

```sh
work=$(mktemp -d)
source=examples/surface/SumList.tel
telomare compile "$source" -o "$work/sum"
telomare compile "$source" --emit native-cost -o "$work/cost"
printf '[1,2,3]\n' | "$work/cost"
printf '[1,2,3]\n' | "$work/sum" --instructions 6 --cells 6
```

The forecast prints `(6, 6, 1)` and the step prints `6`. The three
fields describe a successful dispatch of the **step**.

* The first is the exact debit to the arena instruction meter. It counts
  neither individual CPU instructions nor time spent inside helpers.
* The second bounds live arena value cells during dispatch, including
  inherited values. The third bounds cumulative fresh cells for the
  logical step. Discarded speculative work can increase physical
  allocations. The runtime reclaims those cells before allocating
  replacements.
  The forecast can overcount sharing and reused arithmetic results.
  When the third field is zero the value printer can show the first
  two fields as a list, for example `[1, 1]` for `(1, 1, 0)`.

This experimental [calculation](../proofs/native-recursion.md) runs a
separate program with its own resource limits. It can cost more than the
step. It excludes input staging, result splitting, output, arithmetic
scratch storage and host memory. A cell forecast alone cannot guarantee
that a whole record will fit `--cells`. It is independent of Core reports.

Use identical initial states, inputs and `--jobs` settings. Each successful forecast advances
its own state as if the step succeeded. If execution refuses a record,
resume forecasting from the actual committed state before continuing.

For [Fibonacci](../bench/native/Fib.tel), the serial forecast counts
pending continuations along one path. Try a record that allocates far
more cells than the arena can hold at once.

```sh
telomare compile bench/native/Fib.tel -o "$work/fib"
telomare compile bench/native/Fib.tel --emit native-cost -o "$work/fib-cost"
echo 24 | "$work/fib-cost" --state 42 --jobs 1 --instructions 64
echo 24 | "$work/fib" --state 42 --jobs 1 --instructions 300099 --cells 51
```

The forecast prints `(300099, 51, 300098)`. The step prints `46368`.
With several workers the two branches can overlap, so the forecast
reserves all 300,098 fresh cells plus three inherited cells. **Use the
single-worker reserve only for serial execution.**

The [binary sum shortcut](../proofs/native-recursion.md#serial-peak-space)
computes the value alongside the cost. The step can use that value in
arithmetic, in a pair, as another call's argument or as the next state.
Binding a result and reading it twice incurs one call. Two successive
calls keep both results but can reuse temporary space. At input 18
and state 42, replacing `fib n` with `1 + fib n` keeps the reserve at
39 cells. Computing `fib n + fib (n+1)` needs a reserve of 42.

The same shortcut works [inside another function](../proofs/native-recursion.md#summaries-inside-the-recurrence).
For example, [MapFib](../bench/native/MapFib.tel) maps Fibonacci over
four consecutive numbers. The predictor follows the map driver and
uses a separate Fibonacci calculation for each element.

```sh
telomare compile bench/native/MapFib.tel -o "$work/map"
telomare compile bench/native/MapFib.tel --emit native-cost -o "$work/map-cost"
echo 24 | "$work/map-cost" --state 42 --jobs 1 --instructions 600
echo 24 | "$work/map" --state 42 --jobs 1 --instructions 2842593 --cells 77
```

The forecast prints `(2842593, 77, 2842594)`. The step prints
`[46368, 75025, 121393, 196418]`. With one worker the four stacks use
the same space in turn. With `--jobs 4` they can overlap, so the
forecast reserves 2,842,597 cells.

In [MapCalls](../bench/native/MapCalls.tel), each of eight lanes adds
one to its own seed on every iteration. Try a trillion iterations
per lane with a budget of 3,000 debits for each predictor.

```sh
for mode in native-cost native-span; do
  telomare compile bench/native/MapCalls.tel --emit "$mode" -o "$work/$mode"
  echo 1000000000000 | "$work/$mode" --state 42 --jobs 4 --instructions 3000
done
```

The cost forecast prints `(8000000000038, 62, 59)`. The span forecast
prints `(8000000000038, 2000000000020, 6, 3, 567, 62, 59)`. The map
still runs two batches of four. For [constant increments](../proofs/native-recursion.md#constant-increments)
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

This prints `(33448, 41, 33444)` and `(1605363, 41, 1605218)`. Both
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

This prints `(1000000000003, 6, 3)`. A [range check](../proofs/native-recursion.md#bounded-arithmetic-loops)
proves the product, sum and remainder all fit in immediate numerals.
The predictor still charges for passing arguments and packaging the
result. With a large enough seed the product can allocate before the
remainder shrinks it. The predictor then follows the loop, which may
require a larger prediction budget. It also follows the loop if the
result supplies state, a predicate or further arithmetic.

For a [conditional](../proofs/native-recursion.md#conditional-reports),
the predictor evaluates the predicate once and prices only the selected
arm. The other arm can contain a call that needs the full recurrence.
For example, changing the output to `if n < 2 then 0 else fib n` keeps
the reserve at 39 cells for input 18. At input zero the step pays just
one instruction debit.

The predictor also recognizes [list length and tree counts](../proofs/native-recursion.md#space-for-structural-counts).
Try three inputs with eight nodes each.

```sh
telomare compile examples/surface/Length.tel --emit native-cost -o "$work/length-cost"
telomare compile bench/native/Tree.tel --emit native-cost -o "$work/tree-cost"
for run in length-cost tree-cost; do
  printf '8\n[7]\n[1,2,2]\n' | "$work/$run" --state 42 --jobs 1 --instructions 32
done
```

Length follows only the right spine and predicts 19, 5 and 9 debits.
Tree predicts 35 debits for each input. Its serial reserves are 7, 21
and 18 cells. The numeral `8` lets the runtime compress a chain of
empty left children. The list `[7]` has the same height, but the root
saves a nonempty child. The shorter paths in `[1,2,2]` need fewer
simultaneous stack cells. Walking the input and measuring inherited
values can still take time, even with a small instruction debit.

### Reading the parallel forecast

`--emit native-span` follows the same serial execution and prints
`(work, span, forks, depth, tail, reserve, fresh)`.

* **Work** is the exact logical instruction debit. **Span** adds serial
  stretches and takes the longer child of each independent pair. The
  ratio work/span measures ideal parallelism in these units. It ignores
  finite workers, grain thresholds, memory traffic and retries.
* **Forks** counts independent pairs on the executed path, including
  pairs the runtime may leave serial. **Depth** is the maximum number
  of nested pairs.
* **Tail** bounds fresh address space above the staged arena high-water
  mark. With `k = min(P, forks + 1)`, it adds `127 * k` cells to **fresh**
  when `k > 1`, for partially used allocation regions. Supply `--jobs P`
  to the forecast executable to select this allowance. The last two
  fields give the same live and cumulative cell bounds as the full
  recurrence, including savings from compressed stack frames.
  They can differ from `native-cost` when it uses a shortcut. Tail and
  reserve describe different quantities and overlap in fresh cells.

For [binary sums](../proofs/native-recursion.md#summarizing-a-complete-fork-tree)
like the one in [Fib.tel](../bench/native/Fib.tel), the forecast can
compute an entire call tree's contribution in one pass over the ranks
from zero to the argument. This also works [inside a map](../bench/native/README.md#predicting-parallelism-inside-a-map).

For a [tree count](../bench/native/Tree.tel), the predictor measures
height as well as size. A balanced tree of 1,023 pairs and the numeral
`1023` both cost 4,095 debits and expose 1,023 forks. Their spans are
23 and 2,049. The predictor handles each numeric subtree as a chain of
known length, even [inside an ordinary pair](../bench/native/README.md#predicting-tree-shapes).

For [list lengths](../bench/native/README.md#predicting-list-lengths),
the predictor measures the right spine. A numeral represents a list
of empty trees, so a trillion links can fit in one input word.

```sh
work=$(mktemp -d)
for src in examples/surface/Length.tel bench/native/TailLength.tel; do
  telomare compile "$src" --emit native-span -o "$work/span"
  echo 1000000000000 | "$work/span" --state 42 --jobs 4 --instructions 300
done
```

The first forecast prints `(2000000000003, 2000000000003, 0, 0, 2, 5, 2)`.
The second prints `(1000000000003, 1000000000003, 0, 0, 2, 5, 2)`.
Both traversals are serial. The first resumes once per link to add one.
The second updates its accumulator before each tail call.

[SumList](../bench/native/README.md#predicting-list-sums) also makes
one tail call per link. For `(7,1000000000000)` it adds seven once
and zero a trillion times. With the same settings, its span forecast
prints `(1000000000004, 1000000000004, 0, 0, 2, 6, 2)`. The predictor
skips the run of zeros even when the sum needs wide arithmetic.

With a [right fold](../bench/native/README.md#predicting-right-folds),
each link adds a resume. Saving a zero head and a zero resume tag
keeps the stack compressed until the first nonzero head. For example,
`foldr (flip extendTree) emptyTree (forest i)` needs a forecast reserve
of six cells on `1000000000000` with state 42 and four workers.
On `(7,1000000000000)` that reserve rises to 2,000,000,000,009 cells.
Both forecasts fit the 300-debit predictor budget.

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

## Haskell API

Import [Backend.Arena](../src/Backend/Arena.hs) qualified as `A` and prepare
the core step once.

```haskell
let program = A.prepare step
session <- A.open A.defaultLimits program >>= either (fail . show) pure
result <- A.advance session source sink finish
```

For both execution and forecasting, use `A.prepareForecast step` in
place of `A.prepare step`. It returns `Either A.Failure (A.Program,
Val -> Val -> A.Forecast)`. Apply the function to the previous state
and input. Both values must use the canonical `Core.Value` representation.

`A.open` starts at zero. Use `A.openSeeded limits program seedSource` to
resume from a serialized value. For each call, `source :: IO (Maybe Char)`
supplies one record ending in `Nothing`, `sink :: Char -> IO ()` receives
canonical output, and `finish :: IO ()` acknowledges completion, including
any framing and flush. Callbacks must not re-enter their session.
Success returns step statistics. A typed refusal preserves the old state
and may leave unread input. I/O exceptions propagate after rollback.
The caller owns any bytes already written.

Use record updates such as `A.defaultLimits { A.cells = 4096 }` to set
limits before opening a session. The instruction limit covers flat
dispatch. Arena counters and limits do not provide a time or space
report under the language's cost models.

For in-process callers that want to skip ASCII value parsing and
formatting, `A.advanceVal session inputVal` loads a `Core.Value.Val`
directly into arena cells and reads the output `Val` back with the same
limits and atomic rollback.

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

[Bindgen.Haskell](../src/Bindgen/Haskell.hs) generates native data types,
`Val` codecs and a typed session wrapper over `Backend.Arena.advanceVal`.
Run the [Haskell host](../examples/tictactoe-hs/Main.hs) from a Cabal build.

```sh
cabal build lib:telomare
cabal exec --offline -- runghc -package=telomare -i"$work" examples/tictactoe-hs/Main.hs
```

[Bindgen.C](../src/Bindgen/C.hs) generates a header and C99 source with
the compiled arena tape embedded as static tables. The generated code
marshals values directly into arena cells and decodes results into
session-owned storage. Build the [C host](../examples/tictactoe-c/main.c)
with the [C runtime](../runtime/c/newlang_arena.c) and a C99 compiler on your path.

```sh
cp examples/tictactoe-c/main.c "$work/"
cc -std=c99 -pthread -O2 -Iruntime/c "$work/main.c" "$work/tictactoe.c" \
  runtime/c/newlang_arena.c -o "$work/tictactoe"
"$work/tictactoe"
```

## Checked arena sessions

Use [Backend.Arena.Checked](../src/Backend/Arena/Checked.hs) to check a
budget before running each step. The example uses an illustrative 16 MiB
host array allowance. It uses the same record callbacks as ordinary sessions.

```haskell
import qualified Backend.Arena as A
import qualified Backend.Arena.Checked as C

runChecked step source sink finish = do
  program <- either (fail . show) pure (C.prepare step)
  let scratch = C.Scratch 131072 256
      allowance = 16 * 1024 * 1024
      budget = C.Budget { C.maxWork = 1000000, C.maxSpace = 1048576, C.fuel = 200000 }
  session <- C.open program A.defaultLimits scratch allowance >>= either (fail . show) pure
  C.advance session budget source sink finish
```

Reuse the session for subsequent records with a fresh source and budget.
Use `C.openSeeded program limits scratch allowance seedSource` to resume.
`C.reservation program limits scratch` calculates the combined array payload
bytes for the plan, live session, prediction workspace and temporary arrays.
Opening checks that allowance before reading a seed.

The experimental model `C.requirementsModel` is `arena-requirements-draft1`.
Its staging and bank allowances can
differ from the `arena-dispatch-v1` forecast. Each completed prediction
reports six fields for the step's current state and input.

| Demand field | Unit and meaning | Inclusive limit |
|---|---|---|
| `C.work` | [Dispatch work units](arena-cost.md#plan-and-rules) including instruction, allocation and arithmetic charges | `C.maxWork` |
| `C.space` | Logical arena payload bytes, including fixed arrays, 25 bytes per required cell and 32 bytes per word of bank width | `C.maxSpace` |
| `C.instructions` | Flat instructions including halt | `A.instructions` |
| `C.fresh` | Cumulative dispatch allocation allowance in value cells | Included in work and capacity |
| `C.capacity` | Sufficient value cells including inherited storage and staging | `A.cells` |
| `C.width` | Sufficient 64-bit words per arithmetic bank | `A.bankWords` |

`C.fuel` limits prediction separately. It charges simulated instructions,
value visits, spine scans and addition expansion. Parsing, copying the
snapshot and reclamation are outside that meter. These bounds give no
elapsed-time or process-memory guarantee.

Only **`C.Admitted demand (Right step)` commits state**. An admitted step
can still fail, for example at the output byte limit. `C.Declined demand limits`
lists every exceeded bound. `C.Incomplete reason` means prediction stopped
before reaching a decision. `C.StagingFailed err` precedes prediction, and
`C.InvalidBudget` rejects negative fuel before reading input. Resupply the
record on retry. See the [checked session suite](../test/checked/Main.hs)
for rollback and concurrency tests.

## Arena optimizations

### Scalar map specialization and fusion

The unchecked arena specializes whole steps that preserve state and
return a map or a chain of maps over the input. This [test case](../test/cases/ok_map_five.tel)
applies the same function five times.

```haskell
f x = extendTree (natTree (lengthProduct (forest x) (forest x))) (natTree 1)
step (_, (s, xs)) = (s, map f (map f (map f (map f (map f (forest xs))))))
```

The [matcher](../src/Backend/Arena/ScalarMap.hs) combines the arithmetic
into one sequence per element, avoiding intermediate lists. It also
recognizes [operations inside a single lambda](../test/cases/ok_map_composed.tel).
Each operation must use the
current value to add a literal, compare against a literal with `<`, or
square the value. Literals must lower to zero and successive pairs.
Shared intermediate lists, extra dependencies and unsupported operations
use ordinary dispatch.

Fusion applies automatically to surface and saved core programs,
including with `--jobs`. It uses the existing traversal stack and
requires no SIMD support. Tagged elements, wide tails, unsafe intermediate
arithmetic or insufficient headroom for the original tape trigger
fallback before any output cells are built. Checked sessions and forecasts
continue to use the original tape. A specialized step reports actual
arena allocations and zero active loop fuel slots.

### Sharing recursive calls

When running a `.tel` file, the unchecked arena can combine repeated
calls within one record. In this [Fibonacci example](../test/cases/ok_fib.tel),
several branches need the same smaller Fibonacci numbers.

```haskell
fib n decreasing n
fib n = if n < 2 then n else fib (n - 1) + fib (n - 2)
step (_, (s, i)) = (s, fib (spine i))
```

Expect a warning about exponential fuel. The compiler bounds the original
recursion because the arena can fall back to it even when sharing is available.

The compiler recognizes a single measured function with a literal
threshold, an identity or constant base case, and a sum of two smaller
calls with an optional constant. Children may subtract a positive
literal, divide by a literal, or subtract that quotient from the input.
The step must preserve state and return the function result directly.

The arena processes arguments in decreasing order. Equal arguments
share work while retaining their multiplicity in the sum. Each session
borrows its own traversal stack for at most 256 pending entries. The
optimization works with `--jobs` and requires zero state, a 64-bit host,
input at most 65535, and immediate arithmetic and loop fuel. If a guard
fails, including a limit on speculative work, the original tape decides
the outcome. As with scalar maps, counters reflect actual execution.

Library clients can use `Backend.Arena.prepareCompiled` with the result
of `Surface.Compile.compileFile`. Saved core terms lack the compiler
metadata. Checked sessions and forecasts continue to use the original
tape.

## Other commands

| Command | Purpose |
| --- | --- |
| `telomare types FILE.tel` | Inspect [public types and contracts](../surface-language.md) |
| `telomare check FILE` | Check a program and its proofs |
| `telomare test FILE.tel` | Run [module tests](store.md#content-addressed-tests) |
| `telomare build FILE -o DIR` | Generate the step and its [cost program](optimization.md#cost-reports) |
| `telomare eval FILE.core VALUE` | Apply any Core term to a value |
| `telomare hash FILE` and `telomare show ID` | [Store and recover a Core term](store.md#inspecting-stored-terms) |
| `telomare ir FILE` | Inspect the [first-order intermediate form](compiler.md) |
