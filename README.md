# newlang

A compiler for the language described in `spec.txt`: a total, referentially
transparent language whose programs are step functions over binary trees, and
whose compiler emits two artifacts for every program — the program, and a
*cost program* that bounds the program's time and space on a given input.

The compiler lowers a surface program to Core and derives a cost program
for the resulting step.

    source (.surface)  ->  core term (.core)  ->  run on a backend
                       core cost term (.cost.core)

The compiler is written in Haskell and built with nix.

The [typed surface language](surface-language.md) supports parametric data,
generic library operations, abstract modules and checked recursion. See
the [runnable programs](examples/surface) and the design principles in
[the specification](spec.txt).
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
With [proof-directed optimization](#proof-directed-optimization), the
compiler can use a checked mapping equation to fuse two traversals.

The [Bend proofs](proofs/bend/README.md) cover core iteration, branching,
loop fusion, structural lowering and modeled Reference time and allocation.
A separate check compares the model with the Haskell compiler and arena.

## Building and running

    nix build                 # builds the compiler and runs the test suite
    nix flake check           # compiler tests plus Bend proofs on x86_64 Linux
    nix develop               # shell with ghc, cabal and HLS; then `cabal build`, `cabal test`

    newlang types FILE.surface       # show inferred public types and contracts
    newlang build FILE [-o DIR] [--store DIR]  # writes FILE.core and FILE.cost.core
    newlang bindgen FILE.surface --lang haskell|c [-o DIR] [--name N]
                                     # generate host bindings from Input/Output types
    newlang check FILE [--store DIR] # optionally reuse types, specializations and proofs
    newlang test FILE.surface [--store DIR] [--no-cache]
    newlang hash FILE [--store DIR]  # store a Core term and print its ID
    newlang show ID [--store DIR]    # recover the term as .core text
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

## Content-addressed tests

Run [CountTests.surface](examples/surface/CountTests.surface) twice with
an initially empty store.

```sh
newlang test examples/surface/CountTests.surface  # 3 ran, 0 cached, 0 failed
newlang test examples/surface/CountTests.surface  # 0 ran, 3 cached, 0 failed
```

Each top-level definition named `test` followed by an uppercase letter or
underscore must have type `Bool`. The runner discovers tests in the named
module, including private definitions. A test module can import helpers and
doesn't need a `step`. An empty suite is an error.

Each run checks the source and imports and compiles each test to a
closed Core term. The runner caches [compiler work](#incremental-proof-checking)
and evaluation results separately. The summary counts evaluations.
Change `1 + tally xs` to `2 + tally xs` in
[Counts.surface](examples/surface/Counts.surface) and the two tests that
call `tally` rerun. `testThree` fails and `testSum` stays cached.
Reverting the edit recovers the original results. Even two different
tests that compile to the same constant can share one result.

The runner prints each test's name, outcome, cache status and Core ID.
Cached test failures still cause a nonzero exit. Use `--no-cache` to
check every proof and evaluate every test without reading or writing
the store.

### Incremental proof checking

In [Incremental.surface](examples/surface/Incremental.surface), `nextIndex`
uses the imported `Counts.tally` and `double` is independent of it. Try
changing the imported implementation in a temporary copy.

```sh
work=$(mktemp -d)
cp examples/surface/Incremental.surface examples/surface/Counts.surface "$work/"
newlang check "$work/Incremental.surface" --store "$work/store"
newlang check "$work/Incremental.surface" --store "$work/store"
sed 's/1 + tally xs/2 + tally xs/' examples/surface/Counts.surface > "$work/Counts.surface"
newlang check "$work/Incremental.surface" --store "$work/store"
```

The second check reuses the prelude and all four definitions. The last
check shows which work depends on the implementation of `tally`.

| Definition | Type inference | Specialization | Symbolic proof |
| --- | --- | --- | --- |
| `Counts.tally` | Miss | Miss | Miss |
| `Incremental.nextIndex` | Cached | Miss | Miss |
| `Incremental.double` | Cached | Cached | Cached |
| `step` | Cached | Miss | Miss |

The edit preserves the type of `tally`, so `nextIndex` keeps its inferred
type. Specializing `nextIndex` needs the new body of `tally`. Look for
`infer Incremental.nextIndex [cached]` and
`specialize @Incremental.nextIndex [miss]` in the trace.

Renaming `xs` to `items` throughout a clause, moving the file to another
directory or adding comments preserves all three keys. You can also rename
`tally` and update its callers. The trace prints the current name on hits.
Changing a reference to point to a different binder changes the key.

The [type checker](src/Surface/Typed/Check.hs) stores mutually recursive
definitions together, including their local bindings. It numbers binders
by lexical scope and records the types of referenced definitions,
constructor layouts, visible domains and interfaces. It allocates type
variables and interface adapters relative to the group so earlier edits
can change the compiler's fresh variable counter without invalidating it.
Domain and interface identities remain nominal. The compiler's bundled
prelude has a separate versioned entry tied to its embedded sources.

The compiler constructs a separate proof program for each interface
obligation, including its reachable definitions. It checks a module's
closed bindings together and checks each test, step and rewrite proposal
separately. The [specializer](src/Surface/Elab.hs) keys the first-order
program by a [graph of definition hashes](src/Surface/Semantic.hs).
References use graph indices so cycles and shared dependencies survive
renaming. An executable step includes the functions it reaches and
all eagerly evaluated bindings. Editing an unused function can leave
the step cached even when the function needs its own new proof.

The compiler keeps a table of names and source locations for the current
invocation. It uses this table to label cached programs and regenerates
warnings during name resolution. For example, a rename can introduce a
shadowing warning while preserving the compiled program.

The [proof key](src/Surface/ProofCache.hs) covers the complete
specialized program **before erasure**, including assumptions, assertions,
recursive measures and the prover version. Moving a definition to a
different line preserves its key. Adding an assertion can change the key
even if the emitted Core stays identical.

Only successful symbolic checks enter the cache, along with the set of
recursive instances proved to have a linear path bound. On a hit, the
compiler still checks measure dependencies and termination for the
current program. It parses the source and checks module exports and
equations on each invocation. A failed proof reports the current source
location.

`check`, `build` and `run --backend interpreter` share these artifacts when
given the same `--store DIR`. The test runner uses its usual store.
Use a **trusted local directory**. Checksums detect damaged records,
but anyone who can write valid records can influence proof acceptance
and the program that runs.

### Inspecting stored terms

```sh
id=$(newlang hash examples/surface/DualCount.surface)
newlang show "$id" > recovered.core
newlang hash recovered.core  # prints the same ID
```

`hash` accepts a Core file or the step of a surface program. You can also
give `show` an ID printed by `test`. The store drops identities in
composition and associates composition to the right. Each canonical node
gets a SHA-256 ID from a version prefix, its constructor and the ordered
IDs of its children. Names and formatting disappear. Equivalent programs
with different canonical trees can still have different IDs.

[Core.Content](src/Core/Content.hs) keys derived artifacts by a versioned
operation and its input IDs. For tests, the operation specifies the
evaluator, zero input and Boolean result convention. The store checks
each recovered node and binds result checksums to their keys. A damaged
test result triggers fresh evaluation. Use a trusted local directory
because the checksums only detect accidental damage.

The `test`, `hash` and `show` commands default to `.newlang/store` in the current directory.
Use `--store DIR` to choose another location. Old versions remain available
until you delete the store. Builds and interpreter runs can also
[reuse predictors and contracts](#sharing-analysis-across-builds) with
an explicit `--store DIR`.

## Proof-directed optimization

Try [Fusion.surface](examples/surface/Fusion.surface). It increments
each number inside a list of optional values, squares the results and
sums them. Its `fusion` law lets the compiler combine the two traversals.

```sh
printf '2\n' | newlang run examples/surface/Fusion.surface \
  --backend interpreter --proof-opt --model digits --cost --measure
```

Both versions return `25`. Among the diagnostics on stderr are the
checked law, the candidate reports and the selected step's measurement.

```text
proof-opt: plan 1 examples/surface/Fusion.surface:9:12 applied Fusion.fusion
proof-opt: 0 (time 1890, space 157), 1 (time 1499, space 141), frontier [1], chose rewrite 1
bound:    time 1499, space 141  (digits model)
measured: time 1326, space 53  (digits model)
```

Plan 0 is the original. The compiler checks it first, then tries
[mapping rewrites](surface-language.md#optimizing-maps) individually
and in combination. It checks each proposal from source, skips failed
rechecks and removes identical core terms. `--rewrite-limit N` caps both
source attempts (including failures and duplicates) and the total number
of alternatives, including [stored equivalents](#reusing-checked-rewrites).
The default is seven. A limited search can miss a feasible plan.

* **`run --backend interpreter --proof-opt`** evaluates each cost program
  on the current state and input. By default a rewrite must improve at
  least one bound without raising any, including allocation when published.
  Only the chosen step executes.
* **`build --proof-opt`** without a certification flag chooses the smallest core term.
  The example shrinks from 1,440 to 1,161 nodes. That criterion gives no
  guarantee of lower resource bounds.
* **`build --proof-opt --domain FILE`** chooses one step using the
  published predictors over a [finite domain](#certifying-a-build).
  By default it preserves every bound at every declared boundary.
* **`build --proof-opt --all-inputs`** looks for a [symbolic bound](#certifying-all-inputs)
  that covers every state and input tree.

Both commands require a `.surface` input for optimization. A build
writes the selected step and its own predictor.

```sh
newlang build examples/surface/Fusion.surface --proof-opt --model digits -o /tmp/fusion
printf '2\n' | newlang run /tmp/fusion/Fusion.core
```

### Resource ceilings

Supply any combination of `--max-time N`, `--max-space N` and
`--max-allocation N` to allow tradeoffs. Each ceiling is inclusive
and uses the chosen model's units. An omitted resource is unconstrained.
`--max-allocation` implies `--schema allocation`. Without `--proof-opt`
these checks apply to the original alone. The checked arena has its
own `--max-space` option in bytes.

The [selector](src/Core/Selection.hs) reports the Pareto frontier. It
excludes a plan if another improves at least one bound and raises none
over the compared boundaries. Among eligible plans it minimizes worst
reported time, then space, then allocation when published. An exact tie
favors the earlier plan. All bounds must belong to the same plan.

Try the [two traversals](examples/surface/Tradeoffs.surface) on two inputs.

```sh
printf '[]\n[1,2]\n' | newlang run examples/surface/Tradeoffs.surface \
  --backend interpreter --proof-opt --model digits --max-space 71 --cost --measure
```

| Plan | Fused traversals | `[]` (time, space) | `[1,2]` (time, space) |
| --- | --- | --- | --- |
| 0 | Neither | 590, 60 | 1,005, 78 |
| 1 | Both | **383, 62** | 705, 75 |
| 2 | Left | 552, 60 | **874, 71** |
| 3 | Right | 421, 62 | 836, 75 |

The interpreter chooses plan 1 on the first record and plan 2 on
the second. If no plan fits, it skips the record and retains state.
`--budget N` still checks the chosen time bound after selection. Use
`--max-time N` to let a time limit influence the choice itself.

With `--measure`, the host reports predictor setup once and the elapsed
nanoseconds for prediction and selection per record. These timings are
separate from the modeled step costs. Preparing several predictors and
running them can outweigh the savings. `--prediction-timeout-ms N`
requests a per-record timeout covering prediction and selection after
setup. On interruption the host reports incomplete prediction, skips
execution and retains state. The timeout is best effort. Zero declines
immediately.

### Certifying a build

```sh
newlang build examples/surface/Tradeoffs.surface --proof-opt --model digits \
  --domain examples/surface/Tradeoffs.domain --max-time 874 --max-space 71 -o /tmp/trade
```

The [domain file](examples/surface/Tradeoffs.domain) lists one `state VALUE`
or `input VALUE` per line in host notation. Include state 0 and at least
one input. The compiler checks every state paired with every input,
verifies that successor states stay in the set, compares the complete
results of all plans and evaluates their published cost programs.
This can be expensive. It runs at build time.

Only plan 2 meets both ceilings on the whole domain. Starting at state
0, any stream drawn from these inputs stays within the declared states
and satisfies the per-step ceilings. The emitted program accepts other
inputs too, where only its ordinary predictor applies. Lowering the time
ceiling to 873 leaves no qualifying plan. The build fails before writing
either artifact. The argument works for streams of any length because
each step leaves the next state in the checked set (spec §15.5).

### Reusing checked rewrites

Consider [Fused.surface](examples/surface/Fused.surface). Both traversals
already use composition, so the source has no remaining fusion opportunity.
Its worst space bound on the domain above is 75. A compiler that has seen
[Tradeoffs.surface](examples/surface/Tradeoffs.surface) can recover a
partially fused implementation that fits a space ceiling of 71.

```sh
work=$(mktemp -d)
newlang build examples/surface/Tradeoffs.surface --proof-opt --model digits \
  --store "$work/store" -o "$work"
newlang build examples/surface/Fused.surface --proof-opt --model digits \
  --store "$work/store" -o "$work" --domain examples/surface/Tradeoffs.domain \
  --max-time 874 --max-space 71
```

The first build records three checked equivalences, including the two
alternatives it passed over. In the second build, the compiler recognizes
the fully fused step by its Core ID. It follows a link backward to the
original step and another forward to the version with only the left
traversal fused. The compiler checks both outputs and successor states on
the current domain and selects that version at **time 874, space 71**.
With `--rewrite-limit 1` the search stops after the first link and fails
to find a qualifying plan.

Both `build` and `run --backend interpreter` use the
[equivalence graph](src/Surface/Plans.hs) when given **both** `--proof-opt`
and `--store DIR`. Freshly checked alternatives come first, followed by
stored steps in breadth-first order and then [traversal substitutions](#reusing-a-traversal-in-another-caller).
The compiler prices each distinct step once. The trace identifies the
parent plan, direction, target ID and original law applications. Each
invocation selects plans using its own model, schema and limits.

Whole-step links mean equal results and next states on valid host
boundaries. They do not authorize replacing arbitrary subexpressions.
Only successful source rewrites create links. Passing tests or agreeing
on a finite domain cannot establish one. The compiler checks the current
source before lookup and skips damaged links or missing steps. It trusts
the stored proof history without replaying the original source proofs.
Use a local store whose writers you trust, since a forged link could
change the program that runs.

### Reusing a traversal in another caller

[Projections](examples/surface/Projections.surface) uses a checked
composition law to fuse two maps that extract the second field of each
triple. [ProjectPair](examples/surface/ProjectPair.surface) uses ordinary
`map` in a helper that it calls on both the previous and current input.
The two programs have different step IDs and different state updates.

```sh
work=$(mktemp -d)
newlang build examples/surface/Projections.surface --proof-opt --model digits \
  --store "$work/store" -o "$work"
printf '[(1,2,3),(4,5,6)]\n[]\n' | newlang run examples/surface/ProjectPair.surface \
  --backend interpreter --model digits --proof-opt --cost --store "$work/store"
```

Look for `stored traversal` and `calls 2` in the trace. One proposal
replaces both pairs of maps. For the first record, the digits predictor
reports the following bounds.

| ProjectPair step | Core nodes | Time | Space |
| --- | ---: | ---: | ---: |
| Original | 435 | 347 | 39 |
| Both calls fused | 219 | 171 | 34 |

Why can this proof travel between callers? Suppose the same result field
of the two checked steps is `f(input)` and `g(input)`. Every tree can
serve as the input of a valid boundary. The equality of that field on all
boundaries therefore proves `f(x) = g(x)` for every tree. The same argument
works for the raw state. A result proved only for a singleton list or a
size annotation would be insufficient.

The [matcher](src/Surface/Traversal.hs) recognizes a single unary
traversal or two consecutive traversals in the outer sequence of local
bindings. It compares complete specialized machines, including callbacks,
fuel and return code. The compiler can rewrite one site, several sites or
combine different proofs. It retains shared intermediate values where
needed, emits a new step and checks its resource bounds. Whole-step and
traversal links have separate keys.

### Combining proofs with an e-graph

[Combined](examples/surface/Combined.surface) returns the previous input
and extracts a field from the current input. Its state traversal can
reuse the identity proof from [Relay](examples/surface/Relay.surface).
Its input traversal can reuse fusion from
[Projections](examples/surface/Projections.surface). Only the combination
meets the requested time ceiling for all states and inputs.

```sh
work=$(mktemp -d)
for program in Relay Projections; do
  newlang build "examples/surface/$program.surface" --model digits \
    --proof-opt --store "$work/store" -o "$work"
done
newlang build examples/surface/Combined.surface --model digits \
  --proof-opt --store "$work/store" -o "$work" --all-inputs --contracts \
  --max-time 154+26D+121L+19LD
printf '[(1,2,3),(4,5,6)]\n[]\n' | newlang run examples/surface/Combined.surface \
  --backend interpreter --model digits --proof-opt --store "$work/store" --cost
```

The build reports `e-graph used 2 traversal proofs` and selects a
115-node step. The original has 323 nodes. The interpreter compares the
following digits-model bounds for the first record.

| Plan | Time | Space |
| --- | ---: | ---: |
| Original | 309 | 39 |
| Remove the identity traversal | 274 | 39 |
| Fuse the input maps | 173 | 34 |
| Both | 139 | 34 |

The [e-graph](src/Surface/EGraph.hs) groups bindings that compute equal
values. When two arguments become equal, applying the same specialized
function to either gives equal results. This lets the optimizer share a
previous computation or discover a new match. In
[HiddenFusion](examples/surface/HiddenFusion.surface), removing an
identity map between two other maps exposes a fusion in the next round.

Only stored traversal proofs that hold for every tree enter the graph.
The compiler uses the remaining `--rewrite-limit` slots to bound both
search rounds and extracted alternatives. When there are more choices
than slots, [cost-directed extraction](#cost-directed-extraction) can
help decide which combinations to keep.

### Cost-directed extraction

[Congruent](examples/surface/Congruent.surface) projects the first field
of every input element twice. The second projection maps over a copy
made by `map id`. The identity proof from [Relay](examples/surface/Relay.surface)
lets the two projections share their result. Two implementations have
the same Core size, yet only one meets the time ceiling below.

```sh
work=$(mktemp -d)
newlang build examples/surface/Relay.surface --proof-opt --model digits \
  --store "$work/store" -o "$work"
newlang build examples/surface/Congruent.surface --proof-opt --model digits \
  --store "$work/store" -o "$work" --rewrite-limit 1 --all-inputs --contracts \
  --max-time 151+25D+116L+18LD
```

Look for `cost-directed extraction (digits)` in the trace. The single
alternative slot is enough. Omitting `--contracts` makes the same build
choose by size during extraction and fail the final ceiling check.

| Extraction priority | Core nodes | Time bound | Additional space bound |
| --- | ---: | --- | --- |
| Size | 117 | `161+27D+116L+18LD` | `139+27D+95L+18LD` |
| Resource contracts | 117 | `151+25D+116L+18LD` | `129+25D+95L+18LD` |

The compiler estimates each competing combination in the context of
the caller. Bindings whose alternatives are still undecided keep their
original code. If several edits simplify to the same step, they share
one score and one alternative slot. The
[recurrence analysis](src/Core/Recurrence.hs) uses model-specific traversal
contracts and accounts for sharing without building a predictor for every
combination.

### Keeping time and space tradeoffs

[Frontier](examples/surface/Frontier.surface) returns two copies of the
state and two projections of the input. Removing identity maps lets the
copies share the state. Fusing the projections still leaves a separate
use of the intermediate list. On this record, fusion saves 41 units of
space at a cost of 6 units of time in the digits-model bounds.

```sh
work=$(mktemp -d)
for program in Relay Projections; do
  newlang build "examples/surface/$program.surface" --model digits \
    --proof-opt --store "$work/store" -o "$work"
done
run_frontier() {
  printf '[1,2,3,4,5]\n' | newlang run examples/surface/Frontier.surface \
    --backend interpreter --model digits --cost --proof-opt \
    --store "$work/store" --rewrite-limit 2 "$@"
}
run_frontier
run_frontier --max-space 69
```

| Plan | Time bound | Space bound | Selected |
| --- | ---: | ---: | --- |
| Original | 724 | 110 | |
| Share the state | 613 | 110 | By default |
| Share the state and fuse the projections | 619 | 69 | With `--max-space 69` |

Both runs report `frontier [1,2]`. Requiring both `--max-time 613` and
`--max-space 69` rejects the record because no single plan meets both.

When alternatives compete for slots, the compiler first considers
estimates that meet the universal ceilings. It favors one implementation
per distinct estimate on the Pareto frontier. An estimate dominates
another if the compiler can prove it is no worse in every resource and
better in at least one. Bounds that cross as the input grows can both
survive. If the frontier exceeds the slot limit, the compiler prioritizes
the plans with the slowest growth in time, space and allocation, in that
order. Tied and dominated implementations remain available as backups.
Inconclusive estimates keep their size order, ahead of known ceiling misses.

With `--proof-opt --store DIR`, this ranking applies to builds with
`--all-inputs --contracts`, finite-domain builds and interpreter runs.
For the latter two, extraction uses symbolic estimates without numeric
ceilings. The actual domain or input supplies the concrete bounds for
the final decision. Ordinary smallest-term builds keep size ordering.
Extraction is a bounded search and can miss a better plan. The original
remains available, and the compiler still checks the retained plans under
the requested policy.

### Reusing a Pareto frontier

In the example above, the first run reports `frontier digits [miss]`.
The second reports `frontier digits [cached]`. It skips e-graph saturation
and extraction, prices the same plans on the current record and chooses
the one that fits the new ceiling.

The same store also works for a build with a universal ceiling. After
the two runs above, try the following command.

```sh
newlang build examples/surface/Frontier.surface --model digits \
  --proof-opt --store "$work/store" -o "$work" --rewrite-limit 2 \
  --all-inputs --contracts --max-time 299+50D+241L+38LD
```

This build reorders the saved alternatives. The fused plan now comes
first and the compiler certifies its time bound for all inputs.

The [frontier cache](src/Surface/Plans.hs) stores the retained Core IDs,
proof traces, traversal IDs for contract reuse and the estimates used
when choices competed for slots. Its key covers the caller and its
lowered bindings, cost model, available slots, already known steps and
search version. The compiler checks every traversal lookup again,
including those that found no rules. A newly learned fusion can therefore
invalidate a frontier while an unrelated proof leaves it usable.

When universal ceilings change, the compiler replays the ranking
comparisons on the saved estimates. If a different partial rewrite would
survive, a required finalist is missing or a dependency has changed, it
runs the search again. The cache covers traversal combinations. Source
checking, whole-step lookup and the final resource checks still run on
every invocation. Use a trusted local store.

### Certifying all inputs

The [relay](examples/surface/Relay.surface) returns each input unchanged.
Its source maps the identity over the input spine. Removing this traversal
using the checked identity law makes the cost independent of the number
of elements except for the cost of handling wide numerals.

```sh
newlang build examples/surface/Relay.surface --proof-opt --all-inputs \
  --model digits --max-time 4+2D --max-space H0+1+2D \
  --max-allocation 1+2D -o /tmp/relay
```

This certifies even inputs and states that have never been executed.
The compiler proves the following per-step limits.

| Field | Bound |
| --- | --- |
| Time | `4+2D` |
| Space | `H0+1+2D` |
| Allocation | `1+2D` |

`L = 2 * (|state| + |input|) + 3` counts logical nodes in the whole
boundary. `D` is the binary digit count of `L`. `H0` is the compressed
storage of that boundary with sharing unfolded. A fixed total space ceiling cannot cover
an arbitrarily large input. Write `H0` or `H0+` followed by the allowance
for additional space. Time and allocation take an allowance directly.
Write allowances as `a+bD+cL+dLD` with nonnegative integer coefficients.
You can omit zero terms and coefficients of one on variables. Keep
the terms in this order. For example, `3+D` and `120LD` are valid.
These units describe the selected cost model. Host work such as reading
the input, counting nodes and evaluating a predictor is separate.

The [two-record window](examples/surface/Window.surface) stores each
input as the next state and returns the previous and current inputs.
Its state can grow arbitrarily large. The same analysis certifies a
time bound of `7+4D` and a space bound of `H0+3+4D` without a rewrite.

```sh
newlang build examples/surface/Window.surface --all-inputs --model digits \
  --max-time 7+4D --max-space H0+3+4D -o /tmp/window
```

The [projection example](examples/surface/Projections.surface) maps
`rawSnd` over a list, then maps `rawFst` over the result. The composition
law lets one traversal extract the second field of each triple.

```sh
newlang build examples/surface/Projections.surface --proof-opt --all-inputs \
  --model digits --max-time 120LD --max-space H0+100LD \
  --max-allocation 100LD -o /tmp/projections
echo '[(1,2,3),(4,5,6)]' | newlang run /tmp/projections/Projections.core
# [2, 5]
```

Only the fused plan certifies these ceilings. Its time bound is
`149+25D+121L+19LD`. The proof covers arbitrary trees, including
inputs that do not encode lists of triples. These bounds can be loose,
especially for compressed numerals whose logical size is large.

The [length example](examples/surface/Length.surface) counts the input's
right spine. Its recursive result starts at zero. Each frame adds one,
so the compiler can prove the accumulator stays a numeral and bound the
cost of addition by its digit width. This works under the digits model.
The reference model implements addition with an inner traversal and
the analysis remains inconclusive there.

```sh
newlang build examples/surface/Length.surface --all-inputs --model digits \
  --max-time 120LD --max-space H0+100LD --max-allocation 100LD -o /tmp/length
```

In [reverse and project](examples/surface/ReverseProject.surface),
each step of `reverse` removes one node from the source and adds one
to the accumulator. Their combined length stays constant. The compiler
uses this fact to bound the work of the following map, even when the
input contains large nested elements.

```sh
newlang build examples/surface/ReverseProject.surface --all-inputs --model digits \
  --max-time 190LD --max-space H0+165LD --max-allocation 165LD -o /tmp/reverse
echo '[(1,2),(3,4),(5,6)]' | newlang run /tmp/reverse/ReverseProject.core
# [5, 3, 1]
```

Omit the ceilings to see what the compiler can establish. It compares
certified time bounds by the coefficients of `LD`, `L`, `D` and then the
constant, breaking ties by space and allocation in the same order.
A smaller upper bound can still give a higher report on some inputs.
The output files remain the ordinary step and its matching predictor.

The [analysis](proofs/symbolic-bounds.md) handles projections, pairs,
some conditionals, bounded loops and input-sized traversals with bounded
work per iteration at a given digit width. Nested traversals and some
arithmetic can leave it inconclusive. A build with no certified plan
fails. Use `--domain FILE` for a finite caller or run with per-record
checks instead.

### Reusing resource contracts

Add `--contracts` to an `--all-inputs` build to infer resource bounds
once per distinct unary traversal and reuse them at matching calls.
For example, [DualCount](examples/surface/DualCount.surface) imports
[`tally`](examples/surface/Counts.surface) and applies it to both the
previous input and the current one.

```sh
newlang build examples/surface/DualCount.surface --all-inputs --contracts \
  --model digits --max-time 230LD --max-space H0+200LD \
  --max-allocation 200LD -o /tmp/counts
printf '[1,2]\n4\n' | newlang run /tmp/counts/DualCount.core --state '[7]'
# (1, 2)
# (2, 4)
```

The trace prints one contract for `@Counts.tally#1` and lists two
applications in plan 0. The caller pays for both traversals, the argument
projections and construction of its result.

| Scope | Time bound | Additional space and allocation bound |
| --- | --- | --- |
| One standalone `tally` | `111+18D+126L+20LD` | `94+18D+101L+19LD` |
| Full `DualCount` step | `274+46D+252L+40LD` | `238+46D+202L+38LD` |

For the standalone display, `L` is any upper bound of at least 3 on
the argument's description magnitude. For the step, `L` is the logical
boundary size. In both rows `D = digits(L)`. Add `H0` once to the full
step's additional space to get its total space ceiling.

The compiler checks the model
and specialized Core instructions at each use, so two maps with different
callbacks can have different contracts. Combine `--contracts` with
`--proof-opt` to share contracts across candidate plans. The current
implementation supports single-argument recursion along the right spine.
Unmatched code uses the ordinary analysis. A generic contract can lose
facts specific to a caller. See the [composition rules](proofs/symbolic-bounds.md#composing-traversal-contracts).

### Sharing analysis across builds

Pass `--store DIR` to `build` or `run --backend interpreter` to reuse
analysis from a trusted local directory. Omit it to recompute everything.
The store can influence resource decisions, so only use a directory whose
writers you trust.

```sh
work=$(mktemp -d)
for program in DualCount Length DualCount; do
  newlang build "examples/surface/$program.surface" --model digits \
    --all-inputs --contracts --store "$work/store" -o "$work"
done
printf '[1,2]\n' | newlang run "$work/DualCount.core" --state '[7]' \
  --backend interpreter --model digits --cost --store "$work/store"
```

Watch the `store:` lines on stderr. The imported `Counts.tally` and the
prelude's `length` compile to the same standalone traversal. Their callers
construct different results, so they need separate cost programs.

| Invocation | Traversal contract | Step predictor |
| --- | --- | --- |
| Build `DualCount` | Miss | Miss |
| Build `Length` | Cached | Miss |
| Rebuild `DualCount` | Cached | Cached |
| Run `DualCount.core` with `--cost` | Unused | Cached |

Predictor keys include the canonical step ID, model, report schema and
generator version. Changing to `--schema allocation` generates a new
predictor. The contract key uses the specialized traversal ID, model and
analysis version, so it survives a schema change. A change to the model
requires fresh analysis of both.

The compiler also [reuses source proofs](#incremental-proof-checking),
matches each traversal in its caller and checks the current ceilings.
A finite-domain build also checks
state closure and compares plan outputs on every invocation. The
interpreter evaluates the predictor on each boundary and applies the
current budget. Damaged entries trigger recomputation.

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
| `Core.Selection` | 15.5 | compare reports, check ceilings and certify finite caller domains |
| `Core.Symbolic` | 8.9, 14.2 | prove size-dependent bounds on the generated cost program |
| `Core.Demand` | B.6, B.7 | loop descriptions and storage shared across fields |
| `Core.Build`, `Core.Opt` | | variables to point-free terms; peephole simplifier |
| `Core.Text` | 3.5 | `.core` files, with repeated subterms named |
| `Surface.Parser`, `Lexer` | | the grammar above |
| `Surface.Resolve` | 13 | lexical resolution, shadowing and unused warnings, recursion detection |
| `Surface.Typed.Optimize` | 9.13, 9.16 | recognize checked mapping laws and propose a rewritten step |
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
`cabal exec --offline -- runghc -iexperiments experiments/ObligationChecks.hs` to test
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
  [Content store tests](test/cli/Main.hs) cover selective reruns after
  import edits, reverts, cached failures and recovery from damaged entries.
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
* The interpreter offers a best-effort prediction timeout. A proven
  cutoff relating prediction work to the step budget remains open (14.6).
* Native code generation and a published cost model for the arena engine.
* `where`, guards, as-patterns, and the reserved extensions (5.3, 6.7, 10.6,
  13.11, 14.7).
