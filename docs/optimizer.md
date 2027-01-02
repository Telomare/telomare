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
the definitions made by [sharing expansions](#sharing-expansions).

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

[Layouts](../self-host/Layouts.tel) decides which parts of each value to
build. A layout is a tree of the fields that are used. A pair with one live
field is represented by that field, so a projection of it becomes an alias. For
example, in

```haskell
stats 0 = (1,1)
stats k = let p = stats (k-1) in (fst p+1,snd p+fib k)
use 0 p = fst p
use k p = use (k-1) p
step (_, (s,i)) = (s,use 2 (stats (readNat 0 i)))
```

`use` only looks at the first field of its argument. So the step wants only
the first field from `stats`, and a variant of `stats` that returns a number
never calls `fib`.

### Goals and answers

A **goal** is a routine together with the layout its caller wants. The
**answer** names a routine, the layout it returns and the layout it takes for
each argument. The returned layout covers the wanted one. It can have more
fields, or be the whole value if the original routine serves the call.

A walk goes backwards through a body. It turns the uses of a register into
needs for the operands that define it. At a call it looks up the answer, and
the argument layouts are needs like any other. So one pass carries a need
through any number of pending calls:

| Expression | Needed from it |
| --- | --- |
| `use 2 (change 1 (stats n))` | whole |
| `change 1 (stats n)` | first field, since `use` takes only that |
| `stats n` | first field, since that variant of `change` takes only that |

Answers are stored, and equal goals share one. The work and the size of the
code therefore depend on the number of *different* goals. An earlier design
retried the caller for each call and stopped after a number of visits, which
made long programs suddenly [much slower](history.md#a-table-instead-of-visits).

An unknown goal is settled by walking the body of its routine, which can raise
further goals. Only direct self-calls lead back to a goal in progress. They
start with the assumption that the result is just what the caller wants and
that no argument is used. Each round adds what the body turned out to need,
until the assumptions cover everything. A layout for a list could grow
forever, so after eight rounds the arguments stay whole and the caller gets
the original result. If the result had to grow, the answer is that of the goal
with the larger layout. An answer therefore follows from its goal alone,
whatever was asked before.

### Keeping what exists

Only three places have to agree on a layout: arguments of a call, the result of
a routine, and a value that leaves a decision. All other registers keep the
layout of their operands, even if they have fields that nobody reads. When a
value reaches one of the three places its layout is converted. This is free for
a pair built nearby, since the pair disappears. Another value has to be
projected, and it needs a new pair if two fields are left.

A second walk goes forwards through the actual layouts to avoid that.

* If an exit of a routine returns an existing value, the variant returns all
  of that value. Often this means the whole result, and there is no variant.
* If one arm of a decision returns an existing value, the decision stays whole.

Neither cost is visible in debits. Converting every projection at once made
`insertMap` run 14% more instructions for the same debits.

### Limits

A variant drops work or allocation, but it can also add code. Two
limits apply to a component or the entry block:

* **Code.** The variants of one routine may have 16,384 bindings more than the
  routine itself, counting decisions as one and 16 for each variant. If they
  need more, the component keeps the original and none of the variants.
* **Search.** All goals together may visit 4,194,304 bindings more than one walk
  over every routine. If they need more, the component selects nothing.

The code limit is only compared with a finished search. If a routine is over
it, the component starts again without that routine. So within the search
limit, neither the order of the goals nor the variants of *other* routines
matter. For example, take a program that selects the first field of `stats` and also a hundred fields of

```haskell
conf 0 n = let c = n*(n+1)*(n+2)*... in (c+1,(c+2,(c+3,...)))
```

Each variant of `conf` copies the whole product. With 300 factors the hundred
variants would add 3.3 MB, so `conf` stays as it is. `stats` still loses its
`fib`, wherever it occurs. If the fields of `conf` share nothing, each variant is small and
all of them are made.

The compiler itself comes nowhere near the limits. A budget of 1,024 or
1,048,576 bindings per routine gives the same machine code. But programs can
cross them, and that still changes performance suddenly. If `conf` also had a field with
`fib 20` that nobody reads, 20 selections would take 61 debits and 30 would take
1,313,551. The report does not say when this happens.

There is no estimate of what a variant saves. For the programs we have it
[would not change anything](performance-model.md#what-to-do-in-order).

Members of mutual groups and routines with hidden initializers keep
their arguments and results. Their bodies still use the answers for other
routines.

### Two passes

The passes run in [waves](../self-host/Waves.tel), so a routine has the
answers of everything it calls. Variants made in the same wave are private.
Two components can therefore make the same one. At the end the compiler keeps
the first of several routines with the same origin and code, redirects calls
to the others, and closes the gaps in the numbering.

* **Before fusion** only results are selected and all arguments stay whole. A
  loop with a single result can then absorb its producer. A routine that can
  return an empty list keeps its result, because
  [fusion](#fusing-maps-zips-filters-prefixes-and-left-folds) can compute the
  head of a list right where it is used.
* **After fusion** each eligible routine takes only the arguments it uses.
  An unused argument is passed as zero. Results are selected again, since
  smaller arguments expose more goals.

Recurrence facts are computed after the second pass, so the step and its
forecasts share the same body. See the
[correctness argument](../proofs/native-recursion.md#selecting-fields).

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

## Sharing expansions

The [specializer](compiler.md#specialization) expands a definition that isn't
recursive wherever it is used, because the proofs need the facts around each
use. The passes above need them too. Afterwards most of these expansions are equal.
[Expansions](../self-host/Expansions.tel) keeps one copy and turns the others
into calls.

It runs after all the other passes, and that is the point. By then the program only has routines that
the entry still reaches, so dead code has no influence on what is shared. What a call hides cannot
matter anymore, so **sharing can only cost the calls themselves**. We tried to share
first and to predict what the other passes would need. That was faster to compile,
but [the predictions were wrong](history.md#sharing-expansions-instead-of-decisions) again and again.

The specializer records which registers each expansion got. The optimizer may have
removed, moved or added code since, so this only says where to look. What is left between
these registers can become a call if it has one result and doesn't call the recursive
group it is in. Two such regions are equal if they have the same operations and their registers
correspond one to one. Their numbers don't matter. Otherwise an assertion in one of
them would, since it leaves a gap in the numbers when it is erased.

A call costs a few instructions plus one or two per argument. A region
with `k` arguments becomes a call in two cases:

* **Every path through it does at least `p*(3+k)` units of work.** An operation
  is one unit and a loop is eight. So the call adds about one part in `p` to this code at most,
  whatever the input is. Shared code can contain calls of other shared code, and then each of them
  adds its part.
* **It has at least `4*p*p*(3+k)` operations and decisions.** Here a cheap
  path can become slower by one call. Without this rule, a large function with a
  cheap first case would be copied to all its callers.

Usually `p` is 8. A [limit on the size](#limiting-the-size) makes it smaller.

The call is visible in the meter as one debit, and the forecasts include it. Debits
can grow by more than one part in `p`, because they don't count operations.

There is one more cost when a program runs in parallel. If part of a region has to wait for
something, a loop in the rest of it waits as well. This can make the longest path through a block
longer, by a factor of at most the number of its loops. Recursive calls of the enclosing function are never part
of a region, so a recursion stays as parallel as before.

Two decisions in the backend also looked at calls. They now ask whether a call
can reach a loop, so it makes no difference whether code is shared.
[Scheduling](native-backend.md#scheduling-independent-calls) ignores calls without a loop, and a [map](../self-host/Bulk.tel) doesn't make a
task out of it.

`python3 test/compiler/sharing.py` checks all this. It compiles random
programs with and without sharing, compares their results, debits, cells and longest
parallel paths, and checks the forecasts.

See the [measurements](history.md#sharing-expansions-instead-of-decisions) and the
[correctness argument](../proofs/native-recursion.md#sharing-expansions).

### Limiting the size

`--max-size BYTES` limits the machine code of the step. This is the number that
`telomare compile` prints. An executable also contains the runtime, which always has the same size.

```sh
telomare compile app.tel --max-size 16000
telomare optimizations app.tel --max-size 16000
```

The compiler tries `p` from 8 to 1, and finally the program without any sharing. It takes
the first step that fits. If none does, compiling fails and the error states the
smallest size it found. The second command prints the value of `p`. The same limit gives the same step for
every kind of output. So a forecast with this option describes the step that was compiled
with it. In `telomare build` the limit applies to the `.step` file only.

**This order is a rule of thumb. It doesn't find the fastest step that fits.** A smaller `p`
lets each call add more to the code it replaces, so steps usually get slower. But sharing one large region
can replace several calls inside it. In [one example](history.md#a-smaller-step-can-be-faster) the step with
`p = 4` is smaller and runs fewer instructions for one input, and more for another. Which step is faster
depends on the input. To compare two limits for yours, compile a
[forecast](execution.md) with each of them.

The program without sharing was never the smallest in 150 random programs. It comes last so that
sharing can't be the reason why a limit fails.

The program is optimized once. Each further value of `p` only repeats sharing and emitting the code.
For the compiler itself that takes 3 s instead of the 11 s of a build. These are its sizes:

| `p` | Code, bytes | Debits | Instructions |
| ---: | ---: | ---: | ---: |
| 8 | 7,718,915 | +0.5% | +0.1% |
| 7 | 7,618,166 | +0.5% | +0.1% |
| 6 | 7,216,046 | +0.6% | +0.1% |
| 5 | 6,578,293 | +6.8% | +1.4% |
| 4 | 6,224,154 | +7.1% | +1.4% |
| 3 | 5,863,832 | +8.3% | +1.6% |
| 2 | 5,557,954 | +11.5% | +2.1% |
| 1 | 5,288,752 | +17.9% | +3.1% |

Debits and instructions are for checking its own sources, compared with no sharing. Small programs often have
nothing to share, and then their size is fixed. Of 31 test programs only the four that use `Map` can be made smaller.
Going further than `p = 1` is not worth it. Sharing everything saves 2% more code, and then
the debits almost triple.
