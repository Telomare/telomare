# Can performance be deterministic?

[Optimizer](optimizer.md) · [Native backend](native-backend.md) ·
[Forecasts](execution.md#forecasting-a-native-step) ·
[Scripts behind the numbers](../bench/model)

This is a research report from December 2026. The table of goals from
[section 2](#a-table-of-goals) has since been
[implemented](history.md#a-table-instead-of-visits) with one answer per goal, and the
compiler [shares expansions](history.md#sharing-expansions-instead-of-decisions) by cost. The
measurements describe the compiler before that. A review of the first version
found errors in the machine model and in the search, which are corrected here. The goal it examines: a user sets limits on compile time, binary
size, memory and speed, and the compiler searches for a program within them or
says that it failed. Nobody should need a benchmark to learn which program is
better.

## Summary

1. **Execution model.** Keep the exact meter. Describe the resources of a piece
   of code as a matrix over (max, +), and compose pieces by multiplying. One
   rule then covers work, span, stack, memory peaks and the overlap of
   instructions in a processor. Code size does not fit. It is a set of
   definitions, and the sum of their sizes.
2. **Alternatives.** Replace visit budgets with a table keyed on what a caller
   needs from a definition. Each entry holds a list of implementations.
3. **Search.** Combine lists bottom-up and drop dominated entries. The matrices
   make that sound. Limits prune the lists. An approximation may round time but
   never a limited resource, or it can miss the only program that fits.
4. **Conformity.** Debits, cells and tasks can be exact. Cycles can be
   predicted to within about 1.5 times today, given the path. Most of the
   remaining gap is mispredicted branches and cache misses, and both depend on
   choices the compiler and runtime make. Exact seconds on a shared machine are
   impossible.

So the goal is reachable for a *model* of the machine and approachable for the
machine. We would still need experiments to test the model, but not to choose
between programs.

Determinism is not enough. A compiler can take the same decision every time and
still surprise everyone, for example because of a cutoff at 64 bindings. Small
changes may have large effects, since some add exponential work. But every large
effect should have a reason in the program or in a limit that the user can see.

All measurements are from one Ryzen 9 9950X (Zen 5) at commit `51a4742`.

## 1. What should the execution model be?

### Debits do not determine cycles

We counted hardware events for 107 runs of 31 programs. For each program we
fitted nonnegative weights on the *other* programs and predicted it. The last
column applies the weights to the compiler building itself, which took no part
in the fit.

| Known events | Median error | 90% within | Worst | Self-build |
| --- | ---: | ---: | ---: | ---: |
| Debits | 1.59x | 5.35x | 470x | 7.20x |
| Debits and cells | 1.33x | 3.15x | 4.5x | 2.76x |
| Instructions | 1.27x | 2.17x | 3.5x | 1.70x |
| Instructions, mispredictions | 1.24x | 1.65x | 2.6x | 1.50x |
| Instructions, cache fills | 1.19x | 1.82x | 2.9x | 0.98x |
| All of these | 1.16x | 1.62x | 2.7x | 0.97x |

One debit costs between 3 and 2,844 cycles. No choice of weight repairs that.
Counting a few kinds of events does, even for a program 60 times larger than
any in the fit. But the last two columns use *measured* mispredictions and
fills, so this shows which events matter and not that we can forecast them.

Three pairs of programs isolate what the meter cannot see:

| Pair | Same | Different |
| --- | --- | --- |
| [Branchy](../bench/model/programs/Branchy.tel) and [Predictable](../bench/model/programs/Predictable.tel) | Debits | 3.7x the cycles, from mispredictions |
| [MapFold](../bench/model/programs/MapFold.tel) and [MapFoldCopied](../bench/model/programs/MapFoldCopied.tel) | Debits and instructions of a traversal | 1.4x the cycles from 10,000 keys, from the order of cells in memory |
| `MapLookup` at 100 and 100,000 keys | Code | 20 and 70 cycles per debit |

### One number per block is not compositional

A modern core overlaps neighbouring blocks. We built an idealized Zen 5 from
[microbenchmarks](../bench/model/micro.sh), with nothing fitted to Telomare
programs, and gave it the instruction trace of a run. It predicts whole runs
with a median error of 1.16x and a worst of 1.64x. Adding up the cost
of each block in isolation gives between 0.71x and 3.31x of the same model's
answer. The ratio varies by program, so calibration cannot remove it.

The information that a number loses is *when each result becomes ready*.
Every rule of the idealized machine takes a maximum of clocks and adds a
constant: an instruction starts when its operands and its unit are ready.
A piece of code is therefore a matrix `A`, where `A[i][j]` is the least delay
from input clock `j` to output clock `i`:

| Program | Matrix |
| --- | --- |
| `a` then `b` | the product `B A`, with max for plus and plus for times |
| either arm runs first, both must finish | the entrywise maximum |
| `n` iterations | the power `A^n`; per iteration, the largest cycle mean |
| recursion | the program's own recurrence, over matrices |

This is an old algebra for timed systems. The point is how much of our current
machinery is an instance of it:

* **Work** is a 1×1 matrix.
* **Span** has one clock per result, and a fork takes a maximum.
* **Stack** is the same with heights for clocks.
* **Peak memory** of a piece is a net change and a high-water mark. That pair
  is a 2×2 matrix, and "peak of `a` then `b`" is their product. Two forked
  arms add their peaks instead. That is still monotone, which is all that
  [the search](#3-how-do-we-search-it) needs.
* **Cycles** have one clock per live register, slot and execution unit, and one
  for the time at which everything so far has finished. Without the last,
  a load whose result is overwritten would seem to take no time.

The trace knows every address and that at most 448 instructions can wait at
once. A matrix knows neither. On whole runs, the product of the
matrices of all blocks has a median error of 1.17x and a worst of 1.80x. So
composition itself costs little accuracy here. The largest losses are on
`Reverse` and `Filter`. Without the limit of 448 instructions, the model lets one
loop start long before the loop ahead of it has finished.

We checked it at each scale. The predicted cost of one iteration agrees with
the measured one within 8% for seven of nine loops. The other two are off by
1.33x and 1.59x. For `fib`, the recurrence
`F(n) = end F(n-1) middle F(n-2) start` over 32×32 matrices gives the
answer in milliseconds without running the calls: 24.9M cycles predicted
for `fib 30` and 28.2M measured. With other constants, the same recurrence gives a
stack of 48 words and a span of 51 for `fib 25`, which are exactly the numbers
`--emit native-span` prints.

It also predicted an optimization we had not made. The backend emits `DIV` for
every division, including `x % 16`. The model said that a mask would make
[Dot](../bench/model/programs/Dot.tel) 31% faster. Patching the binary made it
29% faster. An instruction count barely notices, since the patch turns four
instructions of the loop's 67 into three.

### Is it worth the complexity?

The simplest rival is a weighted count of events. On whole runs it has the same
median error as the matrices. If all we wanted were totals, we should stop
there. It has two weaknesses for a compiler that must *choose*. Weights are
averages, so they are least reliable for one changed instruction. And a sum
cannot express span, stack or peaks, which need separate analyses today.

Those analyses are where the algebra could pay first. The forecast modules
have 1,650 lines, much of them closed forms for particular shapes of
recursion. Powers and recurrences of matrices could replace some of those.
Costs that depend on the number of limbs in a numeral would still need
their piecewise treatment. We have not written this version, so the saving is
a conjecture.

### What does not fit

* **Scheduling on `P` workers** is not monotone. Making a task shorter can
  delay the end ([Graham](https://mathweb.ucsd.edu/~ronspubs/75_04_multiprocessor.pdf)).
  Use bounds from work and span.
* **Cache and predictor contents** are state that no small matrix holds.
* **Latency that depends on operands** needs an interval. `DIV` on small
  numerals is why the `Nested` loop is 1.59x off.
* **The front end** of the processor is only roughly modelled. It explains most
  of the optimism on `Map` code.
* **Code size** is not a sum over calls. Two callers of one routine need it once,
  so charging both is too much and charging neither too little. The size of a
  piece is the *set* of definitions it requires. Union is monotone, so
  comparing sets still allows pruning, but sets are rarely comparable.
* **Live memory** depends on which values share cells and how long they are
  reachable. The peaks above assume that pieces allocate independently.
* **Which path runs** depends on the input. We took paths from traces. A
  forecast would use the program itself as the index, as it does for debits.

## 2. How should we represent alternatives?

### Budgets make performance jump

The optimizer specializes a function for the fields its caller uses. It used
to stop after a number of visits. We built a chain that
passes one pair through `k` calls of the same function
([script](../bench/model/cliff.sh)):

| Calls | Debits |
| ---: | ---: |
| 200 | 647 |
| 240 | 767 |
| 245 | 115,362 |
| 300 | 115,527 |

Five more calls make the program 150 times slower. Yet there are only three
functions and two useful layouts in it. The search repeats questions it has
already answered. This is the clearest case we found of performance that
nobody could predict from the source.

### A table of goals

Ask instead: *the best implementations of definition `d`, for a caller that
needs layout `l`, with results represented and placed as `p`*. Store the answer
under `(d, l, p)`. Asking twice costs a lookup. Work is then bounded by the
number of different goals and not by the length of the program that asks.
Database optimizers use the same structure and call it a memo with physical
properties.

An entry holds a list, not a winner. Sharing and recomputing are two
members of one list, as are serial and offered calls. We compared three ways to
consume a generated list twice, for a million elements:

| | Debits | Cells | Cycles |
| --- | ---: | ---: | ---: |
| [Share](../bench/model/programs/Share.tel) the list | 4.0M | 1.0M | 47M |
| [Recompute](../bench/model/programs/Recompute.tel) it | 6.0M | 2.0M | 71M |
| [Stream](../bench/model/programs/Stream.tel) both, without a list | 2.0M | 2 | 36M |

Today the author picks one. Which is best can depend on a limit. For
example, fusing two loops is 5% faster on one worker, while keeping them
apart exposes more parallel work. The compiler is never told the number of
workers, so no local rule can be right.

**Limits of the idea.** Layouts of recursive data can grow forever, so a goal
must cut them at a fixed depth. That bound is local: it depends on the
type and not on how much code came before. Recursive definitions need a
fixpoint for their whole group. And the table shares only answers to
*equal* goals. It does not discover new equations.

**Why not equality saturation?** It keeps all programs reachable through
rewrites, which is more general. It needs its own budget to stop, and choosing
the cheapest program from the graph is
[NP-hard with shared nodes](https://arxiv.org/abs/2408.17042). Our rewrites
mostly go one way, so we do not need it yet. A table can hold rewrites of
one goal as further members of its list.

## 3. How do we search it?

**Drop what is dominated.** If one implementation is no worse than another in
every resource, the worse one can never help. This holds because all entries of
a matrix product are monotone: `A ≤ B` implies `C A D ≤ C B D` in every
context. With one number per block it is false, because a "cheaper" block may
delay its neighbour. The literature on worst-case execution time calls these
cases *timing anomalies*. Timing composes exactly when one kind of them,
where a local delay is amplified, [cannot happen](https://www.jopdesign.com/doc/verifypat.pdf).

**Let limits do the work.** Drop any partial program that already exceeds a
limit. A user's limits then make compilation faster. If an exact search
returns an empty list, no program *in the table* fits. That is a much clearer
failure than "the optimizer gave up", and the compiler must not confuse the two.

**Round time, not resources.** Exact lists grow quickly, so a compiler will want
to merge similar entries. Our first prototype put programs with nearly equal size and memory into one
bucket and kept the fastest. That is wrong. With a limit of 101 bytes, it
preferred `(time 1, size 101)` to `(time 2, size 100)`, and then there was no room
for the next piece of one byte. It reported that nothing fits, and with a slow
third choice it returned a program 100 times slower than the best. Instead, replace an entry only
by one that needs *no more* of every limited resource and is at most slightly
slower. Whatever fits around the first then fits around the second. By
induction the result meets every limit, and its time is off by at most the
product of the errors at each level.

We [tested this](../bench/model/search.cpp) on random programs with
three implementations per site. The costs are invented, so
only the growth is meaningful. On 200 small programs the exact search agreed with
enumeration, and the approximate one kept the limits and its promise. The
entries are the longest list in any of five programs.

| Sites | Exact | Time within 5% | Without memory |
| ---: | ---: | ---: | ---: |
| 10 | 130 | 82 | 53 |
| 20 | 1,223 | 547 | 118 |
| 40 | 25,671 | 7,481 | 329 |
| 80 | gave up | 12,296 | 664 |
| 160 | gave up | gave up | 1,709 |

The search gives up when lists have more than 30,000 entries together or
20 million combinations. All others took under 1.5 seconds.

The last column ignores the limit on memory. Its answer usually needs too much, and
then it proves nothing about what fits. But no program within the limits can be
faster than it, so it is a cheap *lower bound*. Taking the fastest choice at each
site in turn, which is closest to what a sequence of passes does, always gives a
program that fits. It was 7–23% slower than the best we know on average for 10 to 80 sites
and 42% at worst. Together they suggest a search that can stop at any time. Keep
the best program found, the bound, and whether they meet. At 160 sites, where
the other searches gave up, the simple choice is provably within 19%.

**Real programs are narrow.** Search over a graph is exponential in its
treewidth. In the compiler's 1,359 functions the bound for data flow is 3 at the
median and 20 at most, and 96.8% are at most 10, although the largest body
has 160,000 nodes. [Goharshady et al.](https://cse.hkust.edu.hk/~parreaux/publication/oopsla24a/)
extract optimal programs from graphs up to about that width.

**Two open problems.**

* *Shared definitions.* The size of a function counts once however many callers
  it has, so callers are not independent. The call graph's bound is 51, too
  wide for an exact method. We would try one global price per byte, choose
  each function for that price, and adjust the price until the size fits.
  In theory this also gives a lower bound, so the compiler can report how far
  from optimal it might be. This is untested, and forks need more care because
  they take a maximum.
* *Costs that depend on the input.* Two implementations may cross at some `n`.
  Keep both behind a test of `n` if the size is worth it. Otherwise report the
  largest possible loss.

## 4. How close can the machine get?

| Quantity | Between runs of the self-build | Can it be exact? |
| --- | --- | --- |
| Debits, cells, output | Identical | Yes |
| Parallel tasks | 143,516 every time, on 8 workers | Yes |
| Instructions, one worker | 3 parts in 10^10 | Nearly |
| Cycles, one worker | 0.1–5% on our programs | No, but bounded |
| Seconds, busy sibling thread | up to 28% longer | No |

By the fit above, the self-build spends about half its cycles on instructions,
9% on mispredictions and 40% on the cache hierarchy. So conformity is mostly a
question about memory. Four changes would remove uncertainty at the source:

* **Order cells when collecting.** Lists in allocation order cost the same at
  48 MB as in the first-level cache. A scattered tree costs 1.4x. Blelloch and
  Harper [prove](https://www.cs.cmu.edu/~blelloch/papers/BH15.pdf) that
  functional programs get predictable cache costs from a collector that copies
  survivors in the right order. Ours leaves them in place, except in finished
  tasks, so the theorem does not apply to us.
* **Count the beat.** The runtime offers a call to other workers after every
  4,000 debits. `native-span` assumes that forks are free. For `FibBatches` it
  allows a speedup of 7.9 on 8 workers and we measured 1.02. With a beat and
  unlimited workers, `fib 18` cannot exceed 1.4 at all
  ([simulation](../bench/model/beat.py)). Heartbeat scheduling has a
  [proven bound](https://www.chargueraud.org/research/2018/heartbeat/heartbeat.pdf)
  that adds this factor to the span.
* **Avoid branches on data.** Choosing between two cheap values can use a
  conditional move. This costs a few instructions and removes a
  misprediction, about 37 cycles by the fit.
* **Divide by constants without `DIV`.** This is faster and has a fixed
  latency.

What remains should be printed as an interval: "at least this many cycles, plus
at most this many misses". An interval that is too wide tells us
where the design is not yet predictable.

## What to do, in order

Each step is useful alone and has a result that would make us stop. The first
version of this plan began with the runtime. The review convinced us to test
the central idea first, which is a compiler that chooses between
implementations by their cost.

1. **Replace the visit budget with a table of `(definition, layout)`.** **Done.**
   A chain of 1,000 calls costs as little as it should, and the compiler
   builds itself with 1.4% fewer debits. The table has one answer per goal. It copies a
   routine whenever its [share of code](optimizer.md#limits) allows, without
   knowing what the copy saves.
2. **Choose between implementations by cost.** **Done, for a different choice.**
   We wanted to give each goal two answers, the original routine and the variant. But
   taking all variants or none [hardly makes a difference](history.md#sharing-expansions-instead-of-decisions).
   What does is whether an expansion is copied or shared. This halved the
   compiler's code. Sharing costs at most one call for each piece of code, and the work on the
   cheapest path of this code bounds the relative cost of that call for every input.
3. **Compare programs after optimization.** **Done for sharing.** First we shared before the
   other passes and predicted what they would need. Two reviews found
   inputs where that turned 1 debit into 40,019 and 114,627. Now every expansion is
   optimized in its place, and [sharing comes last](optimizer.md#sharing-expansions). Nothing has to be
   predicted, which makes the bound in step 2 hold. It means optimizing copies that
   go away later, which is a quarter of the time the compiler takes to compile itself.
   Any other choice that hides or exposes code should follow the same rule.
4. **Let users limit the size of a program.** **Done.** `--max-size` goes through
   [eight settings](optimizer.md#limiting-the-size) of one number that trades size for speed. It takes the first that
   fits, or fails with the smallest size there is. The compiler can go from 7.7 to 5.3 MB for 3% more
   instructions. The eight sizes are all there is to choose from. A finer choice would decide for each piece of
   code, but the steps are only 1 to 10% apart. This limit is the only one so far that the compiler
   can act on. Debits and memory depend on the input, so a limit on them needs the forecasts.
   So does the question which step is the fastest. The settings are only
   [ordered by a rule of thumb](history.md#a-smaller-step-can-be-faster). [BuildMain](../self-host/BuildMain.tel) keeps
   three parts separate: candidates that compute the same, a limit that rules some of them out, and a
   preference. The next step is to let users name typical inputs. Then the forecasts of the
   candidates can replace the preference.
5. **Write the (max, +) algebra as a Telomare module** and derive span, stack
   and peak from it. The simplest version only replaces existing analyses.
   Stop if it does not remove more lines and proof than it adds.
6. **Add more alternatives**: sharing of values, fusion and offered calls, with
   limits on memory and workers. This needs the general search from section 3,
   which can stop at any time and states a lower bound. Its own limit is counted
   in debits, so that it is reproducible.
7. **Count the beat in `native-span`.** Its numbers change for everyone who
   reads them. Drop the idea if the new bound still misses measured speedups on
   `Fib`, `MapFib` and `FibBatches` by more than 2x.
8. **Divide by literal constants without `DIV`.** Keep the debits as they are,
   so budgets do not move.
9. **Try a copying collector.** It needs exact roots and space for the copies,
   and pointers held by C hosts would move. That makes it the most expensive
   change. First measure how much of the self-build's 40% it could recover.

Leave a cycle model for the target out of the compiler until step 6 works on
debits, cells and span. At that point it is another matrix and not another
analysis.

## Reproducing this

```sh
CPU=4 PYTHON=python3 bench/model/run.sh WORK   # tables in section 1
bench/model/cliff.sh WORK                      # section 2
CPU=4 bench/model/micro.sh                     # constants of the machine
c++ -O2 -o search bench/model/search.cpp && ./search   # section 3
```

Python needs NumPy and SciPy. The scripts read AMD performance counters. The
tables use the median of nine rounds per input, and cycles still vary by a few
percent between processes. [perfrun.c](../bench/model/perfrun.c) counts the events of a whole
process, as used for the self-build. [fit.py](../bench/model/fit.py) accepts
them as arguments.

The model reads an instruction trace, so it explains runs and does not
yet forecast them. We tested one processor and small programs besides the
self-build. We ran the parallel measurements, the patched `Dot` and
the sibling-thread test by hand, without scripts.

## Further reading

* [Heartbeat scheduling](https://www.chargueraud.org/research/2018/heartbeat/heartbeat.pdf), PLDI 2018
* [Cache efficient functional algorithms](https://www.cs.cmu.edu/~blelloch/papers/BH15.pdf), Blelloch and Harper
* [Decalf](https://arxiv.org/abs/2307.05938), where a cost bound is itself a program
* [CerCo](https://arxiv.org/abs/1010.1697), a compiler that carries machine costs back to the source
* [Approximate Pareto sets](https://www.cs.purdue.edu/homes/yexiang/courses/18fall-cs590/papers/papadimitriou2000.pdf), Papadimitriou and Yannakakis
* [Multi-objective parametric query optimization](https://infoscience.epfl.ch/record/206967), Trummer and Koch
* [uiCA](https://arxiv.org/pdf/2107.14210), which predicts Intel basic blocks within about 1%
