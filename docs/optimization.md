# Cost reports and proof-directed optimization

[newlang](../README.md) · [Running and hosting](execution.md) · [Tests and reuse](store.md) · [Compiler internals](compiler.md)

A checked equation gives the compiler another implementation to try.
The cost program for each implementation tells the host what it can
promise. Choose the scope of that promise before setting a budget.

| Goal | Command | Selection |
| --- | --- | --- |
| [Compare one record](#resource-ceilings) | `run --backend interpreter --proof-opt` | Choose again for each state and input |
| [Certify a stream](#certifying-a-build) | `build --proof-opt --domain FILE` | Choose one plan for all listed states and inputs |
| [Cover arbitrary trees](#certifying-all-inputs) | `build --proof-opt --all-inputs` | Prove a symbolic bound for one plan |
| Minimize Core size | `build --proof-opt` | Choose the fewest Core nodes |

Run these commands from the repository root with [newlang on your path](../README.md#run-a-counter).
The [arena's execution limits](execution.md#arena-backend) use separate units.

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

The predictor reserves the compressed size of the entire boundary for the
step (§8.9). It counts shared subtrees once per occurrence, so it covers
any sharing graph. It keeps the logical size for fuel and arithmetic widths.

## Proof-directed optimization

Try [Fusion.surface](../examples/surface/Fusion.surface). It increments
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
[mapping rewrites](../surface-language.md#optimizing-maps) individually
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

The [selector](../src/Core/Selection.hs) reports the Pareto frontier. It
excludes a plan if another improves at least one bound and raises none
over the compared boundaries. Among eligible plans it minimizes worst
reported time, then space, then allocation when published. An exact tie
favors the earlier plan. All bounds must belong to the same plan.

Try the [two traversals](../examples/surface/Tradeoffs.surface) on two inputs.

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

The [domain file](../examples/surface/Tradeoffs.domain) lists one `state VALUE`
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
each step leaves the next state in the checked set (spec §16.3).

## Certifying all inputs

The [relay](../examples/surface/Relay.surface) returns each input unchanged.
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

The [two-record window](../examples/surface/Window.surface) stores each
input as the next state and returns the previous and current inputs.
Its state can grow arbitrarily large. The same analysis certifies a
time bound of `7+4D` and a space bound of `H0+3+4D` without a rewrite.

```sh
newlang build examples/surface/Window.surface --all-inputs --model digits \
  --max-time 7+4D --max-space H0+3+4D -o /tmp/window
```

The [projection example](../examples/surface/Projections.surface) maps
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

The [length example](../examples/surface/Length.surface) counts the input's
right spine. Its recursive result starts at zero. Each frame adds one,
so the compiler can prove the accumulator stays a numeral and bound the
cost of addition by its digit width. This works under the digits model.
The reference model implements addition with an inner traversal and
the analysis remains inconclusive there.

```sh
newlang build examples/surface/Length.surface --all-inputs --model digits \
  --max-time 120LD --max-space H0+100LD --max-allocation 100LD -o /tmp/length
```

In [reverse and project](../examples/surface/ReverseProject.surface),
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

The [analysis](../proofs/symbolic-bounds.md) handles projections, pairs,
some conditionals, bounded loops and input-sized traversals with bounded
work per iteration at a given digit width. Nested traversals and some
arithmetic can leave it inconclusive. A build with no certified plan
fails. Use `--domain FILE` for a finite caller or run with per-record
checks instead.

### Reusing resource contracts

Add `--contracts` to an `--all-inputs` build to infer resource bounds
once per distinct unary traversal and reuse them at matching calls.
For example, [DualCount](../examples/surface/DualCount.surface) imports
[`tally`](../examples/surface/Counts.surface) and applies it to both the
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
facts specific to a caller. See the [composition rules](../proofs/symbolic-bounds.md#composing-traversal-contracts).

See [sharing analysis across builds](store.md#sharing-analysis-across-builds)
to reuse predictors and traversal contracts.

## Combining proofs across programs

The following examples use a [trusted local store](store.md). They show
which proofs can travel between callers, how to combine them and how to
prioritize candidates when the search limit matters.

### Reusing checked rewrites

Consider [Fused.surface](../examples/surface/Fused.surface). Both traversals
already use composition, so the source has no remaining fusion opportunity.
Its worst space bound on the [Tradeoffs domain](#certifying-a-build) is 75. A compiler that has seen
[Tradeoffs.surface](../examples/surface/Tradeoffs.surface) can recover a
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
[equivalence graph](../src/Surface/Plans.hs) when given **both** `--proof-opt`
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

[Projections](../examples/surface/Projections.surface) uses a checked
composition law to fuse two maps that extract the second field of each
triple. [ProjectPair](../examples/surface/ProjectPair.surface) uses ordinary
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

The [matcher](../src/Surface/Traversal.hs) recognizes a single unary
traversal or two consecutive traversals in the outer sequence of local
bindings. It compares complete specialized machines, including callbacks,
fuel and return code. The compiler can rewrite one site, several sites or
combine different proofs. It retains shared intermediate values where
needed, emits a new step and checks its resource bounds. Whole-step and
traversal links have separate keys.

### Combining proofs with an e-graph

[Combined](../examples/surface/Combined.surface) returns the previous input
and extracts a field from the current input. Its state traversal can
reuse the identity proof from [Relay](../examples/surface/Relay.surface).
Its input traversal can reuse fusion from
[Projections](../examples/surface/Projections.surface). Only the combination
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

The [e-graph](../src/Surface/EGraph.hs) groups bindings that compute equal
values. When two arguments become equal, applying the same specialized
function to either gives equal results. This lets the optimizer share a
previous computation or discover a new match. In
[HiddenFusion](../examples/surface/HiddenFusion.surface), removing an
identity map between two other maps exposes a fusion in the next round.

Only stored traversal proofs that hold for every tree enter the graph.
The compiler uses the remaining `--rewrite-limit` slots to bound both
search rounds and extracted alternatives. When there are more choices
than slots, [cost-directed extraction](#cost-directed-extraction) can
help decide which combinations to keep.

### Cost-directed extraction

[Congruent](../examples/surface/Congruent.surface) projects the first field
of every input element twice. The second projection maps over a copy
made by `map id`. The identity proof from [Relay](../examples/surface/Relay.surface)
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
[recurrence analysis](../src/Core/Recurrence.hs) uses model-specific traversal
contracts and accounts for sharing without building a predictor for every
combination.

### Keeping time and space tradeoffs

[Frontier](../examples/surface/Frontier.surface) returns two copies of the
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

The [frontier cache](../src/Surface/Plans.hs) stores the retained Core IDs,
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
