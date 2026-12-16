# newlang

A compiler for the language described in `spec.txt`: a total, referentially
transparent language whose programs are step functions over binary trees, and
whose compiler emits two artifacts for every program — the program, and a
*cost program* that bounds the program's time and space on a given input.

The pipeline has the three stages of `rough_design.txt`:

    source (.surface)  ->  core term (.core)  ->  run on a backend
                       core cost term (.cost.core)

The compiler is written in Haskell and built with nix.

The [typed surface language](surface-language.md) supports parametric data,
generic library operations, abstract modules and checked recursion. See
the [runnable programs](examples/surface) and [design studies](surface-design.md).
Every program gets the [prelude](prelude.md) implicitly. Its [source](lib/Prelude.surface)
includes checked laws alongside the functions they describe. Without any
imports, `foldWith listOps addition [2,3,4]` gives 9 and substituting
`multiplication` gives 24. Combine both with
[`productMonoid`](surface-construction.md) to compute `(9,24)` in one fold.
Use [law-constrained interfaces](surface-language.md#law-constrained-abstraction)
to prove generic algorithms. The optional [algebra library](algebra.md)
includes groups, rings, fields and lattices. Try the same
[polynomial](examples/surface/Polynomial.surface) over two number systems
or compute [Fibonacci numbers](examples/surface/Fibonacci.surface) by matrix powers.
The [functional interfaces](functional.md) include `Functor`, `Foldable`,
`Traversable` and `Monad`. Try [one traversal](examples/surface/Traverse.surface)
with `Maybe` for validation and `List` for enumeration.
The [composition library](lib/Composition.surface) builds checked
implementations for nested collections. See the
[composed traversal](examples/surface/Composed.surface).
The [lawful selection and mapping example](examples/surface/Lawful.surface)
uses two orders on naturals and composes two functors. Its
[generic proofs](surface-obligations.md) depend only on the interface laws.
The [equational calculus](surface-equations.md) lets those proofs combine
several implementations and compare partially applied functions.

The [Bend proofs](proofs/bend/README.md) cover core iteration, branching,
loop fusion, structural lowering and modeled Reference time and allocation.
A separate check compares the model with the Haskell compiler and arena.

## Building and running

    nix build                 # builds the compiler and runs the test suite
    nix flake check           # compiler tests plus Bend proofs on x86_64 Linux
    nix develop               # shell with ghc, cabal and HLS; then `cabal build`, `cabal test`

    newlang types FILE.surface       # show inferred public types and contracts
    newlang build FILE [-o DIR]      # writes FILE.core and FILE.cost.core
    newlang bindgen FILE.surface --lang haskell|c [-o DIR] [--name N]
                                     # generate host bindings from Input/Output types
    newlang check FILE               # errors and warnings only
    newlang run FILE [options]       # act as a host (also accepts a .core file)
    newlang eval FILE.core VALUE     # apply any core term to a value
    newlang ir FILE                  # show the first-order intermediate form

`run` is a host in the sense of item 8: it holds the state, reads one input
value per line, supplies exact node counts, and prints one output per line.

    $ printf '(12, 18)\n(1000, 35)\n' | newlang run examples/gcd.surface --backend interpreter --cost --measure --model digits
    bound:    time 282, space 45  (digits model)
    measured: time 251, space 33  (digits model)
    6
    bound:    time 507, space 71  (digits model)
    measured: time 401, space 53  (digits model)
    5

The predictor reserves the compressed size of the entire boundary for the
step (§8.9). It counts shared subtrees once per occurrence, so it covers
any sharing graph. It keeps the logical size for fuel and arithmetic widths.

By default, `run` uses the arena for both surface programs and saved core
steps. Its [resource limits](#arena-backend) apply even without `--checked`.
Pass `--backend interpreter` to use the interpreter and its cost/budget
options (`--cost`, `--measure`, `--model`, `--schema`, `--budget`). Mixing
options from both backends is an error.

The interpreter's `--cost` option prints the cost program's bound before each step,
`--measure` prints the exact cost under the chosen model, `--model reference`
(default) or `digits`, `--budget N` rejects steps whose time bound exceeds N,
`--state VALUE` sets the first state. Values are written `12`, `(a, b)`,
`[a, b, c]` or `"text"`.

## Arena backend

The [default backend review](experiments/DefaultStudy.md) compares CLI
performance and lists the remaining cost and admission work.
The [execution study](experiments/ExecutionStudy.md) measures subsequent
improvements to parser reuse, decimal handling, dispatch and CLI input.
The [execution profile](experiments/ExecutionProfile.md) separates
prepared execution from session costs and profiles the full CLI.
The [dispatcher study](experiments/DispatcherStudy.md) measures how the
arena's optimized dispatch loop and unboxed counters reduce Haskell heap
allocation while preserving arena cell accounting.
The arena machine and the experimental workspace cost predictor now
share one instruction implementation. The [shared dispatch study](experiments/SharedDispatch.md)
checks both against their original loops. Each still enforces its own
instruction limit.
The [division study](experiments/DivisionStudy.md) explains how the arena
computes 32 quotient bits per iteration within the existing scratch space.
The [decimal study](experiments/DecimalStudy.md) covers processing up to
nine decimal digits at a time and sizing the output buffer for a single
wide number from its significant digits.
The [limb study](experiments/LimbStudy.md) measures the cost of moving
wide values between the arena and arithmetic workspace, including the
work needed to decrement loop fuel.
The [instruction and allocation study](experiments/CellStudy.md) covers
the arena's flat instructions and fixed internal counters.

Use `--backend arena` to select the default explicitly. Both backends accept
`--state VALUE`. The arena parses the seed under the input and storage
limits and computes its exact size before reading stdin.

    $ printf '1\n2\n3\n' | newlang run examples/counter.surface --state 5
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
The [CLI reader](experiments/Reader.md) decodes input in chunks and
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

### Scalar map specialization and fusion

The unchecked arena specializes whole steps that preserve state and
return a map or a chain of maps over the input. For example,

~~~haskell
step (_, (s, xs)) =
  (s, map (\x -> x < 8) (map (\x -> x * x + 1) (map (\x -> x + 1) xs)))
~~~

The [matcher](src/Backend/Arena/ScalarMap.hs) combines the arithmetic
into one sequence per element, avoiding intermediate lists. It also
recognizes the equivalent single lambda
`\x -> let t = x + 1 in t * t + 1 < 8`. Each operation must use the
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

The [scalar map study](experiments/ScalarMapStudy.md) documents the
resource checks and compares session times and pair counts.

### Sharing recursive calls

When running a `.surface` file, the unchecked arena can combine repeated
calls within one record. For example, this program evaluates just 19
distinct recursive cases for input 20.

~~~haskell
fib n decreasing n
fib n = if n < 2 then n else fib (n - 1) + fib (n - 2)
step (_, (s, i)) = (s, fib i)
~~~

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
tape. The [recursive sharing study](experiments/RecursiveStudy.md)
describes the resource checks and session measurements.

### Multicore record processing

Use `--jobs N` to request up to N arena workers, capped at the number
of processors available to the runtime. The default is one.

~~~sh
newlang run examples/gcd.surface --jobs 4 < pairs.txt
~~~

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

### Checking arena budgets from the CLI

Add `--checked` to `run` to predict each record before
executing it. Supply all three caps. The first two apply to each step,
and the third applies when opening the session.

~~~sh
printf '1\n18446744073709551616\n2\n' |
  newlang run examples/counter.surface --backend arena --checked \
    --max-work 11 --max-space 370 --array-bytes 16777216 --show-demand
~~~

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
state. See [CLI checks and timings](experiments/CheckedCLI.md).

### Forecasting one arena step

Pass a program, previous state and input to the experimental native
forecaster. It accepts both source and saved step files.

~~~sh
newlang arena-cost examples/gcd.surface 0 '(55,34)'
~~~

For this example the step takes 129 flat instructions including halt.
The forecast allows 36 value cells and one 64-bit word per arithmetic
bank. It follows the full logical computation without session limits,
so forecasting itself can be expensive. It never commits a step.

[Arena dispatch v1](experiments/ArenaCost.md) defines the structural
work score and the separate storage and host fields. This draft does
not provide a portable core cost program, physical guarantees or a
budget decision.

The forecast and checked session predictor share the
[arithmetic charge rules](experiments/ArithmeticStudy.md) for all six
intrinsics. Each computes operand sizes from its own value representation.
The [checked session API](#checked-arena-sessions) uses native staging
bounds directly without a separate portable arena planner.

### Haskell API

Import [Backend.Arena](src/Backend/Arena.hs) qualified as `A` and prepare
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

### Host bindings (Haskell and C)

An ordinary `.surface` module can double as its own host interface schema by
defining `Input` and `Output` as data declarations or wire aliases such as
`wire Output = List Action`. Bindings support `Nat`, `Bool`, `Char`, `Text`,
`Raw`, lists, pairs and monomorphic data. Only types reachable from
`Input` and `Output` appear in the generated API. The host validates
Unicode scalar values and marshals text as UTF-8.

The [game](examples/tictactoe.surface) implements `decodeInput` and
`encodeAction` at its raw boundary. Generated bindings use the stable
tag-and-field-list format described in section 9.3 of the spec. Internal
data uses the structural representation, so keep these adapters explicit.

    newlang bindgen examples/tictactoe.surface --lang haskell -o examples/tictactoe-hs --name TicTacToe
    newlang bindgen examples/tictactoe.surface --lang c       -o examples/tictactoe-c  --name tictactoe

- **Haskell** ([Bindgen.Haskell](src/Bindgen/Haskell.hs)): generates native
  ADTs, `Val` codecs, and a typed session wrapper over `Backend.Arena.advanceVal`.
  Run the example host with `cabal exec --offline -- runghc -iexamples/tictactoe-hs examples/tictactoe-hs/Main.hs`.
- **C99** ([Bindgen.C](src/Bindgen/C.hs) + [newlang_arena.c](runtime/c/newlang_arena.c)):
  generates `<name>.h` and `<name>.c` with structs/enums/tagged unions,
  direct arena-cell marshalling (with a session-owned decode bump arena),
  and the compiled flat arena tape embedded as static C tables — no
  Haskell runtime required:

      cc -std=c99 -O2 -Iruntime/c -Iexamples/tictactoe-c \
        examples/tictactoe-c/main.c examples/tictactoe-c/tictactoe.c \
        runtime/c/newlang_arena.c -o tictactoe && ./tictactoe

### Checked arena sessions

Use [Backend.Arena.Checked](src/Backend/Arena/Checked.hs) to check a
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
Its [staging and bank allowances](experiments/ReservationStudy.md) can
differ from the `arena-dispatch-v1` forecast. Each completed prediction
reports six fields for the step's current state and input.

| Demand field | Unit and meaning | Inclusive limit |
|---|---|---|
| `C.work` | [Dispatch work units](experiments/ArenaCost.md#plan-and-rules) including instruction, allocation and arithmetic charges | `C.maxWork` |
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
record on retry. See the [checked session study](experiments/CheckedStudy.md)
for rollback and concurrency tests.

## Cost reports

Both `build` and the interpreter accept `--model reference` (the default) or
`--model digits`. Each model supports `--schema standard` (the default) or
`--schema allocation`. The compiler writes a versioned comment on the first
line of each cost file, for example `-- newlang-cost 1 reference allocation`.
Ordinary core readers ignore the header. `Core.Report.parsePredictor` reads
it and rejects missing, duplicate or unsupported metadata.

| Schema | Runtime tree |
| --- | --- |
| standard | `(time, space)` |
| allocation | `(time, (space, allocation))` |

Time bounds work under the selected model. Space bounds peak
live storage including the input. Allocation bounds all storage created
during the step, including cells later released. Both storage fields use
§6.1 units. The input reserve contributes to space alone.

`Core.Report` publishes the layouts, meanings and units. Decode with
`decodeReport` and use `lookupBound` by name. An absent field returns
`Nothing`. The host derives a predictor from the step when running a
`.core` file. Prediction, execution, measurement and `--budget` use the
same model. When switching models, choose a budget in the new units.

### Intrinsic prediction

The `digits` predictor uses the same longest matching library terms as the
evaluator. It prices `add`, `monus`, `mul`, `lt`, `eq` and `divmod` using
`Core.Cost.primCV`. The generated file is still ordinary core. In Haskell,
use `Core.Report.predictor Digits WithAllocation step` for the extended
report.

The host prepares either predictor once with `Core.Eval.preparePredictor`.
It computes initial storage by walking compressed cells directly. The
portable core definition uses a worklist with logical node count as fuel.
See [initial storage](experiments/InitialSpace.md) for measurements.
The host also recognizes the complete `spineInfo` definition and walks ordinary pairs
until it reaches the terminal numeral. It then computes the remaining
length and work directly. Long ordinary lists still require a traversal.

`newlang eval` uses this path for saved predictors with valid metadata.
In Haskell, apply `preparePredictor` to the result of `parsePredictor` or
`predictor` and reuse the resulting function across input boundaries.
Ordinary step evaluation and measurement are unchanged. When the helper
is unrecognized the portable core scan still runs, which can be expensive
for large numerals. See [the experiment](experiments/NumeralScans.md).
See [prediction performance](experiments/PredictionPerformance.md) for host CPU,
heap and bound comparisons against direct execution.
The [native prediction experiment](experiments/NativeStudy.md) evaluates the same
resource descriptions directly in Haskell.
The [structured graph study](experiments/GraphStudy.md) compares general-purpose
optimizations on both step programs and portable predictors.
The [value lifetime study](experiments/LifetimeStudy.md) measures frame size,
CPU and live heap under three slot reuse policies.
The [root map study](experiments/RootStudy.md) tests precise collection on
the same frame layouts using a separate tracing heap.
The [fixed-capacity evaluator](experiments/ArenaStudy.md) runs core programs
with packed root maps, a bounded cell array and multi-limb numerals.
The [arithmetic study](experiments/WorkspaceStudy.md) measures its separate
scratch budget and tests large operands.
The flat arena dispatcher [rotates scratch banks](experiments/BufferedRotation.md)
when a wide division reuses the previous divisor and remainder. Collection
and step boundaries invalidate the saved addresses.
The [control study](experiments/ControlStudy.md) bounds saved loop fuel and
compares recursive evaluation with a flat instruction dispatcher.
The [boundary study](experiments/BoundaryStudy.md) tests streaming input,
output size checks and serialization of shared results.
The [stateful arena host](experiments/HostStudy.md) runs successive steps,
checks exact sizes for shared state and commits after output succeeds.
The [reclamation study](experiments/ReclaimStudy.md) compares four ways to
recover space between steps, including sparse and nearly full arenas.
The [collection pause study](experiments/PauseStudy.md) measures how retained
state affects latency and bounds collector work given allocation and survival limits.
The [static collection study](experiments/StaticStudy.md) derives those limits
from the compiled graph, arena configuration and dispatch budget.
The [loop field study](experiments/FieldStudy.md) tracks which elements survive
a list transfer and separates early results from continuing loop state.
The [arena integration review](experiments/ArenaIntegration.md) describes
the packaged engine and its CLI. The [conformance review](experiments/ArenaConformance.md)
shows why a successful dispatch alone cannot guarantee a record will fit.
The [arena prediction study](experiments/PredictionStudy.md) checks the
first prototype against flat execution and measures how often cumulative
allocation would rule out a program that fits with collection.
The [survivor study](experiments/SurvivorStudy.md) compares three ways
to bound reachable cells and collection work along the predicted path.
The [follow-up study](experiments/WindowStudy.md) measures how many
root checks the predictor can skip using the remaining arena capacity.
The [spaced root-sum study](experiments/SumWindowStudy.md) compares
that approach with summing root sizes and tests a portable core term
for the accounting update.
The [scheduled root-sum study](experiments/SiteWindowStudy.md) generates
slot selection in core and checks the cost of skipping it on both engines.
The [straight-line block study](experiments/BlockStudy.md) generates the
whole dispatch predictor in core and measures the cost of inspecting
compressed numbers inside trees.
The [compressed subtree study](experiments/SurveyStudy.md) uses exact
node counts to skip numeric suffixes after projections and subtraction.
The [child reuse study](experiments/ChildStudy.md) separates the cost of
recomputing node counts from repeated traversal of the same children.
The [tail projection study](experiments/TailStudy.md) tests incremental
sizing and deferred traversal across consecutive projections.
The [nested head study](experiments/HeadStudy.md) measures how many
head sizes to retain when several suffixes stay live.
The [conditional predictor study](experiments/BranchStudy.md) tests
survey placement and metadata reuse across branch joins.
The [join study](experiments/JoinStudy.md) compares reusing incoming
child descriptions with returning them from the selected branch.
The [repeat study](experiments/RepeatStudy.md) extends portable arena
prediction to loops and compares four ways to account for active fuel.
The [loop state study](experiments/StateStudy.md) measures when carrying
child descriptions avoids repeated traversal.
The [traversal profile](experiments/ProfileStudy.md) attributes predictor
instructions to individual surveys and repeated suffix counts.
The [suffix count study](experiments/CutStudy.md) measures sharing one
count between projections inside a loop.
The [joint survey study](experiments/JointStudy.md) tests computing both
child descriptions in one traversal inside compiled loops.
The [branch demand study](experiments/DemandStudy.md) uses surviving
metadata reads to select joint surveys.
The [right-child study](experiments/RightStudy.md) measures when counting
one child can supply the other child’s metadata.
The [left prefix study](experiments/PrefixStudy.md) extends that approach
to sites where the predictor needs both child descriptions.
The [conditional return study](experiments/ReturnStudy.md) measures sharing
those descriptions between iterations through branch joins.
The [list head study](experiments/FlatStudy.md) measures when a single
check can establish that every element remaining in a loop is numeric.
The [fuel reuse study](experiments/LinkStudy.md) tracks loops where
the fuel and a state field advance together.
The [numeric head survey](experiments/FrontStudy.md) measures how to
avoid restarting traversal when list elements reach 64.
The [numeral width study](experiments/WidthStudy.md) measures counting
storage one limb at a time in the generated predictor.

### Collective storage in loops

Both predictors can bound a collection of elements once while a loop
moves them between fields. The compiler checks which cells can come from
the initial group and which can be newly allocated. For example, `monus`
can create a fresh numeral tail while retaining only existing elements.
A missing proof leaves the conservative field bounds in place.

The `digits` predictor uses the Recurrent policy. It skips group setup
for repeats whose body always returns a literal zero flag, including the
one-shot branches used to implement conditionals. Those branches still
contribute to the proof for any enclosing loop. The reference predictor
continues to consider every repeat. See the [policy comparison](experiments/DigitsGroups.md).

## The surface language

Here is a complete program. It accepts a list of raw trees, keeps the
numerals and returns their sum. A raw input always has a finite right
spine, so `rawList` can give us all the elements. `decodeNat` returns
`Nothing` for a malformed numeral.

```haskell
total xs = sum (mapMaybe decodeNat xs)
law emptyTotal = total [] == 0
law singletonTotal n = total [rawNat n] == n

step (_, (s,i)) = (s, total (rawList i))
```

See the [language guide](surface-language.md) for signatures, contracts,
module exports, derived operations and recursion. The [prelude guide](prelude.md)
covers total list operations, explicit policies, and the distinction between
a proved law and an executable property. Inspect the full inferred interface
with `newlang types lib/Prelude.surface`.

## How it is put together

| Module | Spec | What it does |
| --- | --- | --- |
| `Core.Term`, `Core.Value` | 2, 3 | terms; values with zero-spines stored as integers |
| `Core.Eval` | 3 | value semantics, optionally with intrinsics |
| `Core.Library` | 7, A | defining terms, intrinsic recognition and native meanings |
| `Core.Cost` | 6, 7 | the reference machine (exact time and space), and the `digits` model |
| `Core.CostProgram` | 14, B | the reference and intrinsic cost translations |
| `Core.Report` | 14.1 | model metadata, report layouts and named bounds |
| `Core.Demand` | B.6, B.7 | loop descriptions and storage shared across fields |
| `Core.Build`, `Core.Opt` | | variables to point-free terms; peephole simplifier |
| `Core.Text` | 3.5 | `.core` files, with repeated subterms named |
| `Surface.Parser`, `Lexer` | | the grammar above |
| `Surface.Resolve` | 13 | lexical resolution, shadowing and unused warnings, recursion detection |
| `Surface.Elab` | 9, 10, 13 | specialization by partial evaluation, match compilation, contracts as obligations |
| `Surface.Prove` | 12 | symbolic execution with linear arithmetic; the six floor rules |
| `Surface.Linear` | 12.2 rule 5 | exact feasibility of linear inequalities over naturals |
| `Surface.Lower` | 11 | recursion to `repeat`: fuel, explicit stacks, threaded size bounds |
| `Surface.Interp` | | direct interpreter of the intermediate form, for testing |

The seven core forms are `id`, `zero`, `fst`, `snd`, pairing, composition
and `iter(f)`. On `(fuel, state)`, the iterator applies `f` to the state
once per right-spine node of fuel. For example, `iter(<zero,id>)`
maps `(3,5)` to `8`. The body needs no continuation flag.

Branches and early exit are [derived forms](src/Core/Term.hs). The compiler
recognizes their canonical expansions and uses the same short-circuit
instructions for evaluation and prediction (spec §6.0). A stopped state
is a fixed point, so further iterations can be skipped. Core files use
unary `iter`. Rebuild cost artifacts together with programs.

Recursion. Each group of mutually recursive functions becomes one `repeat`
running a small machine, one transition per iteration. If every recursive
call is a tail call there is no stack; otherwise frames hold the live
variables of each continuation. With N a bound on the number of calls and c
transitions per call, the fuel is c·N, including the base case:

| Accepted by | N |
| --- | --- |
| 11.2, single call along the right spine | length of the argument + 1 (the argument with one extra spine node is the fuel when all calls are tail calls) |
| 11.2, other single or disjoint calls | 2·bound + 1, where the bound on the argument's node count is threaded from the boundary sizes (11.7) |
| 11.3, one call per path | m + 1 |
| 11.3a, proven automatically | 2·B·m + 1 |
| 11.2 overlapping calls, or 11.3b | B^(m+1), with a warning |

The [termination and fuel argument](proofs/termination-and-fuel.md) derives
these bounds and accounts for the transitions used by continuation frames.

Proofs. Contracts, annotations, match coverage and measure decrease all
become "this value is nonzero" obligations in the intermediate form. The
prover runs each body symbolically, forking on tests of unknown values,
unfolding calls with known constructors or fully concrete inputs within
the proof budget, and checking arithmetic by [integer elimination](proofs/linear-arithmetic.md).
Each branch remembers abstract primitive results so repeated tests can
use earlier facts. When proving `step`, the compiler works backwards
from obligations to determine which values only need a spine length.
It can also bound a choice between two numeral literals by their interval.
If the proof fails or exhausts its statement budget, it retries with
the original bindings and exact branch splits. Neither optimization
changes the emitted program. See the [completeness checks](experiments/Completeness.md)
for examples and remaining gaps. Projection can generate many constraints
and large coefficients can require many cases. When a
function with no contract of its own (say `map`) has obligations that depend
on its caller, it is verified at each call against the facts known there,
with hypotheses that recursive calls break dropped (rule 6, 9.8). After
proving, obligations are erased. The [obligation soundness argument](proofs/obligations.md)
explains the six rules and their assumptions. Run
`cabal exec --offline -- runghc experiments/ObligationChecks.hs` to test
generated obligations against the direct interpreter.

Rule 6 can also use an arithmetic annotation as the induction hypothesis.
For example, the following step proves that mapping preserves list length
without an explicit contract on `map`.

```haskell
step (_, (s, i)) =
  (s, (map (\x -> x + 1) i :: (\r -> length r == length i)))
```

## Testing

The [prover performance study](experiments/ProverPerformance.md) compares
the integrated optimizations with the previous implementation. The
[branching study](experiments/Branching.md) compares the integrated prover
with each optimization in isolation. Both include reproduction instructions.

`cabal test` (run by `nix build`) checks, without external dependencies:

* B.5a: the library against arithmetic, and intrinsics against their
  defining terms on arbitrary trees.
* B.5b: on 4,000 random terms and the named terms, the reference machine
  against the evaluator, the `digits` model never above the reference model,
  the simplifier, text round trips, and **the cost program's bounds never
  below measured cost**. Each term runs inside a step that projects its
  input from the boundary. The median and maximum ratios were 1.0 and 3.0
  for time and about 1.32 and 4.63 for space. The tests also check that
  the report covers the initial reserve plus measured peak fresh storage.
* Collective storage checks compare the reported space with measured
  fresh peaks for both models, including shared and separately allocated
  equal elements. Run `sh experiments/run-digits-demand.sh` for the full
  four-policy comparison.
* Run `cabal test arena-test` for [arena regressions](test/arena/Main.hs).
  The suite checks source and serialized steps, slot reuse, root maps,
  forced collection, tight arithmetic and control limits, and shared
  state across steps. It injects read, partial-write and flush failures
  and verifies the state after each failure. The standalone studies share
  these checks and collect timing data separately.
* `cabal test cli-test` launches the executable to check backend selection,
  saved steps, state initialization, record framing and recovery after
  resource refusals. It also checks prelude laws, rejects false laws and
  exercises the [prelude examples](test/prelude) on both backends.
* Surface programs in `test/cases`: expected outputs or expected compile
  errors; cost bounds against both models on each step; and 60 random steps
  each, comparing the compiled term with the direct interpreter, which also
  checks every proven obligation at runtime.

The [resource prediction proof](proofs/resource-prediction.md) explains why
the Reference and Digits rules bound a whole step and lists the assumptions
behind the implementation. Run `sh experiments/run-description-checks.sh`
to check intermediate descriptions and peak storage with retained inputs.

## Decisions the spec left open

* **Annotations** use `::` to check a domain or refinement. Use
  `assert p e` to prove a local condition and return `e`.
* **Equality** uses `==` for naturals and `same` for raw trees. For
  declared data, `deriveEq` takes a description and explicit field
  comparisons. See [Change](examples/surface/Change.surface).
* **Constructor layout** at the host boundary uses `(tag, [fields])`
  for tagged sums. The [game](examples/tictactoe.surface) decodes host
  inputs and encodes outputs explicitly.
* **The step's parameter** is taken to have the shape `((ns, ni), (s, i))`
  with `ns` and `ni` numerals, since the host guarantees it (8.2, 8.4).
  Nothing is assumed about `s` and `i`.
* **A `let` is recursive** (13.7), so `let i = i + 1 in ...` is a cyclic
  definition and an error.
* **The `digits` cost model** (7.3) charges each intrinsic one unit plus
  its work and allocation. The work table in `Core.Cost` counts ordinary
  pairs on a spine and binary digits in its terminal numeral.

## Where the spec and the implementation differ, or the spec is wrong

* **The simplifier can change space slightly** in either direction, because
  frames hold different values. It never increases reference time in the
  tests, and it runs before the cost program is derived, so bounds stay
  sound.

## Not implemented

* First-class modules. Use imports and pass individual operations as
  static arguments.
* General inference for computed measures. The checker tries structural
  descent and natural argument projections. Use `decreasing` for a
  computed rank.
* Implicit preconditions (9.5) propagate through unfolded (non-recursive)
  callers and one level of recursive function; a recursive caller that
  relies on a callee's partial match needs a stated contract.
* Rule 6 tries one folded result at a time. Arithmetic predicates may
  capture the function's arguments and use primitives and prelude
  `length`. Unrelated captures, arbitrary recursive helpers in arithmetic
  expressions and stronger invariants can still require a stated contract.
* The host runs prediction to completion before applying `--budget` (15.5).
  Prediction itself has no time limit (14.3).
* Native code generation and a published cost model for the arena engine.
* `where`, guards, as-patterns, and the reserved extensions (5.3, 6.7, 10.6,
  13.11, 14.7).
