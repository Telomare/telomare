# The executable optimizer

[Compiler](compiler.md) · [Native backend](native-backend.md) ·
[Correctness](../proofs/native-recursion.md#executable-transformations) ·
[Measurements](../bench/native/EXPERIMENTS.md)

These passes run on a verified program, after its proofs have been erased.
They remove intermediate data and shape the loops that the
[backend](native-backend.md) turns into machine code. Steps and forecasts
use the same result.

## Selecting results and arguments

Use `telomare ir FILE.tel` to read the verified program and
`telomare optimizations FILE.tel` to see which calls survived simplification.
The numbers after `#` identify the same specializations in both views.
The report counts static call sites across both arms for every entry
target and each target whose count changed inside a function. It also counts
the helpers introduced by sharing before unreachable code is removed.

[Optimize](../self-host/Optimize.tel) takes a certified program and
groups functions by the calls that survive proof erasure. For example,
suppose a list counter `f` calls `g` only in an assertion and `g` calls
`f` on a shorter list. Verification checks their mutual recursion.
The optimizer can turn `f` into an accumulator loop even if the step
also calls `g`. If only the assertion needs `g`, the optimizer skips
it entirely. Merely dropping unreachable functions would miss the
first case.

This separation applies to a fixed specialization. A proof can still
change which functions reach the optimizer. For example, if the only
cycle through `g` uses the assertion, deleting it can let the specializer
inline `g` into the step. The regression gives `g` a recursive call of
its own so both builds exercise the same specialization boundary.

The same edges determine which components the entry needs and which
can run in parallel in [waves](../self-host/Waves.tel). A
component only needs what the compiler has learned about the routines it
calls, and they are all in earlier waves. The waves follow from the call
graph, so the number of workers doesn't affect the result. A singleton publishes a summary of its simplified result
before accumulator conversion, scheduling or batch selection. Mutual
groups consume these facts without assuming anything about peers.
Only the step starts with known boundary sizes. Function parameters
have local register numbers and initially unknown sizes.

[Executable](../self-host/Executable.tel) simplifies a certified block
into `Body Nat`. A binding or decision names a register, and a decision
returns one value to its suffix. Proof statements have no constructor
in this representation. A backwards demand pass drops unused bindings
and decisions. [RuntimeBlock](../self-host/RuntimeBlock.tel) consumes
this representation and produces `Body Site`. Only the latter carries
captures, offers and joins. Each change in evaluation order computes
the live sets for the new order.

[Demand](../self-host/Demand.tel) first analyzes results between local
simplification and loop fusion. It follows projections backwards from their uses.
Each register needs either its whole value or a tree of selected
fields. At this stage tests, arguments and escaping results need the whole operand.
Joining uses across arms produces a single layout for the shared
definition. A pair with one live child becomes that child, so a
projection at the caller can become an alias. The analysis writes the demand next to the
name of each binding, so it can follow the parts of a decision in parallel.

Local simplification already handles a projection of a visible pair.
Demand can also change both exits of a decision or generate a routine
for a previously processed singleton component. Calls with compatible
inputs can reuse a routine for the same selection of fields. The original remains
available to whole-value callers. After dropping unused computations,
every remaining recursive call must be able to use the same layout.
If an update needs a discarded field, or an exit hides a required
constructor, the caller keeps the original layout. To limit duplicated
code, a variant may contain at most 64 bindings and decisions in total,
counting both arms before final alias elimination. Local decisions
do not duplicate a function and have no such cap. See the
[correctness argument](../proofs/native-recursion.md#selecting-result-fields).

When a wrapper returns another call directly, that call needs exactly
the wrapper's requested layout. When the wrapper builds a new pair,
simplification first drops unused fields. A backwards walk then
determines what the remaining computations need from their callees.
For example, selecting the second field of `(snd p,fst p+2)` only
needs the first field of `p`.

The compiler keeps pending requests for function and layout pairs.
It retries a caller after its dependencies enter the cache. Each root
request allows 128 visits including retries and cache hits. An
unsupported dependency or an exhausted budget discards the tentative
definitions and leaves the original call intact. A direct recursive
callback would need a termination argument spanning both the call
chain and each walk over a fresh body. The pending list makes the
work bound explicit and allows sibling requests to share results.

After fusion and result specialization, the compiler chooses one
argument layout per eligible routine. It visits callees first, so a
wrapper that just forwards a parameter can inherit the callee's demand.
This also lets a result variant use fewer input fields than its source.
Unused arguments take zero in their existing slots. A single selected
child goes directly into its slot. Two selected children share a pair.
The existing simplifier removes projections of known pairs, including
the work that computed discarded fields. The decision rewrite can do
the same when a caller builds the argument in different branches.

The analysis starts with no demand on recursive arguments. It adds
fields needed to build the next iteration's arguments until the layout
supplies every read. An unchanged argument in the same slot already
has that layout. Swapping slots can require additional fields. If eight
rounds do not establish coverage, the original arguments stay intact.
Builtins, mutual groups and routines with hidden initializers retain
their input conventions. Their calls to earlier components still use
the selected layouts. The compiler computes the final recurrence facts
after this pass so the step and forecasts share the same executable
body. See [argument layout safety](../proofs/native-recursion.md#selecting-argument-fields).

Selecting argument fields can expose another opportunity to select
result fields. For example, if `use` reads only the first field of
its second argument, the call `use 2 (stats n)` introduces a projection
of `stats n`. The compiler runs result selection on those projections,
including ones in recursive updates once their argument layout is
established. It can then eliminate the work producing the second field
inside `stats`. A whole-value use of the same register still keeps both
fields.

Both passes generate routines. Each component numbers them from a range
of its own and adds them to a private cache in front of the shared one.
After the wave the compiler publishes them for later waves. Two components
in one wave can therefore make the same routine. At the end the compiler
keeps the first of several routines with the same origin and code, redirects
calls to the others, and closes the gaps in the numbering.

New result variants may in turn use fewer input fields. The compiler
visits the components in waves again, since they now include generated
routines, and gives each one a local worklist. When a visit generates routines, it puts those routines ahead
of the requesting caller. Each task records the first fresh ID from
that visit. The generated bodies and the returning caller already use
the layouts of older targets. Applying only changes from that ID onward
prevents projecting an argument twice. The compiler composes successive
selections for callers that have yet to run.

A completed result variant can serve another caller even if it now
takes fewer fields than its source. For example, selecting the first
result of `change k (x,y) = (x+2,y+1)` can leave a routine taking only
`k` and `x`. A later caller with a pair must pass its first field.
The compiler computes this selection relative to the source's current
arguments, skipping projections already performed. Equal layouts allow
a direct call. If the source lacks a required field, the compiler
tries a new specialization.

Each component and the entry block pay for their own worklist.
Start with 128 units plus one per binding or decision in the caller,
up to 256 units total. Charge one per visit, including retries that
only adapt calls. This bounds repeated scans even for very large
callers. The earlier 128-request limit for resolving dependencies of
one result selection still applies independently.

Charge each new definition for its size and for the portion of that
size that remains after crediting eliminated bindings. For instance,
a 20-binding variant of a 25-binding source costs 35 units, while the
same size variant of a 40-binding source costs 20. Count both arms
and use the simplified result before further argument narrowing.
This estimates static work removed. It cannot predict which arm runs
or how many times the caller will execute. Reusing an existing routine
adds no definition charge.

Consider calls in the order of the rewrite. Each call spends from the
remaining allowance only when its whole request succeeds, including
all new dependencies. For example, a wrapper may request a helper
before its own cost is known. If the wrapper is too expensive, discard
the provisional helper and its charge. A later call can still select
that helper directly. Definitions already requested successfully in
the same visit remain available. This also makes a cache hit free
even when the last successful request spent all the available credit.

The first pass visits requests in rewrite order. For each newly
generated definition, compare the original and surviving `Invoke`
binding IDs. Redirecting a call to a variant preserves its ID. Only
a missing site counts as an eliminated call. Sum the savings across
new dependencies. Reusing a cached definition earns no further credit.

Give priority to eliminating calls to branching recursive routines.
[Executable](../self-host/Executable.tel) supplies the same test for
fusion and specialization. Add consecutive self-calls, take the larger
count across a decision's arms, then add calls in the shared suffix.
A maximum greater than one signals branching recursion. Two calls in
mutually exclusive arms can still represent a linear loop. An unknown
callee earns ordinary call credit.

When the budget is tight, try to make room for the cheapest missed
request that eliminates a call to a branching routine. If that cannot
be done, try the cheapest missed request that eliminates any call.
In either case lower the ceiling for requests below that priority
and retry the visit at most once under the original total limit.
Compare attempts first by the number of calls removed to branching
routines and then by total calls removed. Keep the first on a tie.

These are static estimates. The test ignores argument sizes and the
frequency of each branch. Requests within each class still compete in
rewrite order. See the [ordering experiment](../bench/native/EXPERIMENTS.md#prioritizing-call-elimination)
and [competing recursive calls](../bench/native/EXPERIMENTS.md#competing-recursive-calls).

At the worklist limit, finish pending tasks with result generation
disabled and apply outstanding argument changes. The eight local
checks for recursive arguments still apply separately. See the
[comparison with whole batches](../bench/native/EXPERIMENTS.md#choosing-specializations-individually).

[ValueFacts](../self-host/ValueFacts.tel) keeps canonical operands,
known pairs and a short list of reusable projections and arithmetic
expressions. Six recent expressions bound search and retention.
A call clears that list. Division stays separate so a projection can
still select the single-result primitive. Arms inherit the enclosing
facts. Only a choice between existing operands records its alternatives
in the continuation. Distributing a node count requires both
alternatives to have known sizes. This removes the traversal in
[SelectedTree](../bench/native/SelectedTree.tel).
[Subtree](../bench/native/Subtree.tel) selects an unknown projection
on one path and keeps the walk.

[Recurrence](../self-host/Recurrence.tel) describes an iteration
before scheduling. It records the tested parameter, cutoff, base,
recursive arm, individual decreases, result registers, tail positions,
invariant parameters and other calls. The result analysis can use
these registers directly. Only the forecast assigns a debit price to
an edge. Mutual groups use ordinary lowering.

For example, try this program with the two inspection commands.

```haskell
score [] = 7
score (_:xs) = score xs + 3
step (_, (s,i)) =
  let xs = map (\x -> (x,x)) (forest i)
  in (s,(length xs,score xs))
```

The map preserves the spine. The unit count traverses the input
directly, and the score becomes seven plus three times that count.
If the mapped value also escapes, the producer stays live. The same rules
apply inside a recursive caller. A test such as `null xs` can inspect
the original spine even when the mapping function branches. A unit
count of an append can count its inputs separately and add the results.
We split one level per original count to bound code growth on shared
expressions. Reusing a unit count requires it to precede its consumers.

A subset of unary right folds also acquires a
hidden accumulator. The caller still supplies one argument. The loop
initializes the new slot from the base literal and the compiler
analyzes the transformed body again before scheduling it.

## Fusing maps, zips, filters, prefixes and left folds

```haskell
step ((_,n),(s,i)) = (s,sum (map (\x -> n + length (forest x)) (forest i)))
```

[Fusion](../self-host/Fusion.tel) recognizes the element calculation
and the left fold after simplification. In this example `sum` supplies
a seed of zero and adds each mapped value to the accumulator. The
generated loop takes the map's arguments and the seed. It advances
one input link at a time without allocating the mapped list.
`telomare optimizations` identifies both source functions and the new
loop. Sites using the same producer, consumer and input position share the loop.

A producer can also advance two lists together. This dot product
stops as soon as either list is empty.

```haskell
step (_, (s,i)) =
  let product x y = length (forest x) * length (forest y)
  in (s,sum (zipWith product (forest s) (forest i)))
```

A fold over `zip` that reads both fields with `fst` and `snd` has
the same cost. After fusion the simplifier can see both the pair
constructor and the projections. It removes the constructor if no
other use remains. Returning pairs from a filter keeps them intact.

The compiler recognizes the two empty tests and the two immediate
tails in the recursive call. Each input can absorb a single-use map,
even after the zip has fused with its consumer. This version of the
dot product has the same cost as the first.

```haskell
step (_, (s,i)) =
  let sizes xs = map (\x -> length (forest x)) xs
  in (s,sum (zipWith (\x y -> x*y) (sizes (forest s)) (sizes (forest i))))
```

A nested zip can supply an input too. The combined traversal stops
when any input ends. A single map result passed to both inputs stays
shared.

Each cursor can also filter its own input. For example, with state
`[2,5,1,4]` and input `[1,2,3,4,5,6,7,8]`, this returns `[(5,4),(4,5)]`.

```haskell
step (_, (s,i)) =
  let a = filter (\x -> 2 < length (forest x)) (forest s)
      b = filter (\x -> 3 < length (forest x)) (forest i)
  in (s,zip a b)
```

Rejecting 2 advances only the state cursor. Once 5 passes, it waits
while the other cursor skips 1, 2 and 3. A filter on the completed
pair advances both cursors on rejection.

Each input can run its own pipeline of maps, filters and prefixes.
In this example the first `take` counts accepted elements. The second
counts raw elements, so only 4 passes the second filter. On the same
state and input the result is `[(5,4)]`.

```haskell
step (_, (s,i)) =
  let sizes xs = map (\x -> length (forest x)) xs
      a = take 2 (filter (\x -> 2 < x) (sizes (forest s)))
      b = filter (\x -> 3 < x) (take 4 (sizes (forest i)))
  in (s,zip a b)
```

A hidden argument counts how many input pipelines are ready for the
current row. A waiting cursor can supply its original head directly.
If the pipeline computed a new value, the loop carries that value
across retries in another argument. This avoids repeating callbacks
or consuming the last element of a prefix twice. The last pipeline
never needs to save its value.

A nested zip feeding a filter on one side of an outer zip stays
separate because retrying that filter would need to advance a group
of inputs together.

A stage can skip the element, produce one element, update one
accumulator or return the final answer. For example, this pipeline runs in a single traversal.

```haskell
step (_, (s,i)) =
  let sizes = map (\x -> length (forest x)) (forest i)
      small = filter (\x -> x < 7) sizes
      big = filter (\x -> 2 < x) small
  in (s,foldl (\a y -> a*2+y) 3 big)
```

A rejected element skips all subsequent tests and updates. If every
element is rejected, the fold returns its seed. When the output is a
list, only accepted elements need a continuation frame. A count such
as `length (filter p xs)` adds one per accepted element. The same
rule supports a literal seed and a fixed positive increment.

A prefix stage can end the whole traversal. `takeWhile` stops at
the first failed test. Each `take` counts the elements that reach it.
For example, this program returns `[3,4]` on `[1,2,3,4,5,6,7,8]`.

```haskell
step (_, (s,i)) =
  let sizes = map (\x -> length (forest x)) (forest i)
  in (s,take 2 (filter (\x -> 2 < x) sizes))
```

Reversing the last two stages to `filter (\x -> 2 < x) (take 2 sizes)`
returns the empty list on that input. Both numbers reach `take` before
the filter discards them. At the start of each iteration the loop
checks all remaining `take` counts. Even an upstream filter stops immediately
when a downstream count reaches zero.

A slice can also skip an initial prefix. On the same input, the
following program sums 3, 4 and 5. It skips the first two element
calculations and stops before the sixth.

```haskell
step (_, (s,i)) =
  let sizes = map (\x -> length (forest x)) (forest i)
  in (s,sum (take 3 (drop 2 sizes)))
```

`drop` counts only elements reaching its stage. A preceding filter
still needs to evaluate its predicate to decide which elements count.
`dropWhile` tests up to and including the first failure. It passes that
element and every subsequent one to the next stage. Each `dropWhile`
has a private flag, so two predicates can stop at different positions.
Two calls that already return shared suffixes stay separate when
fusion would copy the retained list.

The compiler follows register uses back from consumers to producers.
For example, specialization emits the two maps below before either sum.
Both sums can use the same generated loop, each with its own input.

```haskell
step (_, (s,i)) =
  let sizes xs = map (\x -> length (forest x)) xs
      a = sizes (forest s)
      b = sizes (forest i)
      c = sum a
      d = sum b
  in (s,(c,d))
```

Fusion replaces the call at the consumer's position. A capture
computed between a map and a fold is available there. If only one
arm of a decision consumes a map, the other arm can skip it entirely.
The surviving operations keep their order. A checked `head` uses
the same rule, even when several checks precede the projection.

Independent left folds over the same list can share a traversal.
Here the compiler groups three folds. Their combined loop is the
only consumer of `ys`, so the map can fuse into it. Each forest
length is computed once.

```haskell
step (_, (s,i)) =
  let ys = map (\x -> length (forest x)) (forest i)
      a = sum ys
      b = product ys
      c = foldl (\acc x -> acc*2+x) 3 ys
  in (s,(a,b,c))
```

The loop carries each accumulator in a separate argument. It builds
the result tuple once at exhaustion. For an empty input it returns
`(0,1,3)`. A proved count such as `length` on a filtered input can
join the group with a fixed seed and increment.

If the caller combines the answers, the loop can return the combined
value directly. For example, changing the final line above to
`in (s,(a+b)*c)` makes the loop add and multiply its final accumulators
once. The caller receives the number without allocating a three-field
tuple. For `in (s,((a,b),c))` the loop builds just the requested shape.
The same rule applies to searches after resolving any missing answers.

The compiler follows uses across unrelated bindings. The calculation
must use only literals, group answers and its own earlier results.
Only its final value may be needed afterwards. A decision ends the
scan, and calls stay in the caller. For example, if one branch still
needs `a` and another needs `b`, the tuple keeps both available.
The compiler uses a separate loop for a custom result expression,
which can increase code size. All calls still return one value.

Within a straight sequence of bindings, the compiler keeps one open
group per input. An unrelated computation can supply a later seed.
Reading any result closes that group before the read, so a fold seeded
by `b` starts a new group. Decisions close all groups. Each arm and
the continuation can form their own groups.

Removing the intermediate list requires a single remaining use after
grouping. Returning the list alongside the results keeps it available
even when the folds combine. An update may branch, call other functions
and capture invariant parameters. Reading the remaining list or
changing another parameter prevents recognition as a left fold.

Searches such as `any`, `all` and `find` stop on the first decisive
element. For example, this program visits only the first three input
links on `[1,2,3,4,5,6,7,8]`.

```haskell
step (_, (s,i)) =
  let sizes = map (\x -> length (forest x)) (forest i)
  in (s,headMaybe (filter (\y -> 2 < y) sizes))
```

The Prelude expresses `headMaybe` as a search with an always-true
predicate. The former `uncons` implementation exposed both the head
and tail to the optimizer even though the caller wanted only the
head. Checked `head` uses a first projection. The compiler still
requires proof that the list is nonempty. A search that changes
another parameter on the recursive call or returns the remaining
tail keeps its original traversal.

An independent search can join a group that already needs the whole
input. For example, the following program computes each forest length
once. On the same input, `any` tests only the first three lengths and
`sum` uses all eight. The result is `(36,True)`.

```haskell
step (_, (s,i)) =
  let ys = map (\x -> length (forest x)) (forest i)
  in (s,(sum ys,any (\x -> 2 < x) ys))
```

Each search saves its first answer and skips its predicate on later
elements. A miss evaluates the original default at exhaustion, even
when that default calls another function. A fold seeded by a search
result must wait for that search to finish.

When every consumer is a search, the loop stops as soon as all of
them have answered. On the same input the first `find` below succeeds
at 2. Only the second predicate runs on 3, 4 and 5. The loop returns
`(Just 2,Just 5)` without mapping the last three elements.

```haskell
step (_, (s,i)) =
  let ys = map (\x -> length (forest x)) (forest i)
  in (s,(find (\x -> 1 < x) ys,find (\x -> 4 < x) ys))
```

A composed map can still run its elements in parallel. Forking them
requires one input and one result per element. To keep independent
work available to workers, the compiler keeps such a map separate
from a zip, filter or fold when the element computation directly calls a function with multiple
self-calls on one control-flow path. The decision appears in
`telomare optimizations`. This is a static estimate. Small inputs can
pay extra allocation and dispatch costs even with a single worker.
For standalone searches, groups containing only searches and bounded
prefixes the compiler favors early exit even for branching callbacks.
This avoids starting expensive work on a suffix that may never be
needed. A late match can lose the benefit of parallel execution.

Rebuild the compiler and regenerate steps, forecasts and instruction
budgets together. The portable inspection format, public call arity,
checkpoint encoding and host ABI are unchanged.
