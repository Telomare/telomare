# Predicting repeats in portable core

**Use WindowFuel as the experimental baseline with a 32-cell allowance.**
On a 32-link list used as fuel it reduced predictor dispatch from
105,438 to 7,475 instructions. On nested fuel it also avoided most of
the repeated traversal. It costs extra tape space and can lose when
every allocation needs a root check. Keep FullFuel as a comparison.

The [generator](BlockPrediction.hs) now handles repeats, including
nested repeats and conditionals, in four experimental modes. The
[previous join modes](JoinStudy.md) retain their original scope. The
production engines, CLI and admission behavior are unchanged.

## What crosses an iteration

The generated predictor uses a core repeat with the original logical
fuel, so the program size is independent of the number of iterations.
The carried state includes the value, spine length, ordinary prefix,
unshared storage and exact logical node count. It also carries the
instruction count, additional work score, maximum bank width and
SumWindow accounting state. Child caches are dropped at the loop
boundary. The work score has no physical time calibration.

* Enter counts once. Zero fuel passes the initial state through.
* Each executed body contributes its selected instructions and one Back.
  A zero flag returns the new state without charging for a fuel decrement.
* A nonzero flag charges for the decrement even when it exhausts fuel.
  Ordinary pairs expose an existing tail. A compressed numeral can need
  scratch words for the old value and new cells for the decremented value.
* A refresh inside the body counts every active fuel alongside the
  scheduled slot roots. A continuing Back protects the next state, the
  old fuel and all enclosing fuels before replacing the current fuel.
  Only a numeric decrement can allocate on Back, so the old fuel's
  limb count suffices there. Pinned state and its annotation remain
  separate charges.

A hand-checked nested case has a live bound of 12 cells. Pinned state,
outer fuel and old inner fuel each contribute three. The new state
contributes two and the first of two newly allocated limbs contributes
one. The mapped slot set is empty. All four generated versions agree.

## Fuel strategies

* **FullFuel** carries the same exact description for fuel as for state.
  Each continuing edge describes the tail, even if no check needs it.
* **DeferredFuel** retains the current fuel value, ordinary prefix and
  numeric width. For an ordinary suffix a refresh uses the original
  description and current spine length to recover the exact cut and
  survey its storage.
* **IncrementalFuel** carries current storage. For direct boundary fuel,
  the [head survey](HeadStudy.md) can certify that every head is numeric.
  Dropping an ordinary link then subtracts the pair and the removed
  head's limb count. Uncertified ordinary tails use an exact scan on
  each continuation. Numeric tails always get their own width.
* **WindowFuel** uses the incremental rule on certified fuel and defers
  scans of other ordinary tails until a refresh. The scan expression
  appears at each potential allocating site inside the loop.

## Results

[Dispatch counts](RepeatStudy.csv) measure execution of the generated
predictor on a step modeled with capacity 65,536 and allowance 32.
The final columns show warmed [arena CPU time](RepeatTiming.csv) in
microseconds. The list and nested fuel cases prepend one item per turn.

| Case | FullFuel | DeferredFuel | IncrementalFuel | WindowFuel | Full µs | Window µs |
|---|---:|---:|---:|---:|---:|---:|
| Numeric fuel 32 | 6,672 | 5,777 | 5,934 | 5,939 | 97 | 87 |
| List fuel 32 | 105,438 | 12,392 | 7,462 | 7,475 | 1,410 | 108 |
| Nested fuel 12 | 38,545 | 9,042 | 52,156 | 9,856 | 529 | 137 |
| Reverse eight items | 57,488 | 46,590 | 60,406 | 46,612 | 807 | 643 |
| GCD of 34 and 21 | 4,856 | 4,662 | 4,695 | 4,695 | 83 | 79 |
| Sum six items | 97,712 | 97,379 | 97,439 | 97,444 | 1,390 | 1,404 |
| Fibonacci of 5 | 146,853 | 145,877 | 146,036 | 146,056 | 2,229 | 2,227 |

The 32-link list case fell from 25,488 to 1,884 fresh cells and from
six collections to zero. Its [peak occupied cells](RepeatSpace.csv)
fell from 142 to 131. Peak runs include input loading and force a
collection before every dispatch allocation. Timing uses collection
on exhaustion, includes setup, loading and decoding, and takes the
median of five warmed batches in fixed order. Small differences are
inconclusive.

The [root-check experiment](RepeatPressure.csv) compares allowances
zero and 32 on identical inputs. With zero allowance, the nested fuel
case refreshed 12 times and WindowFuel took 56,021 instructions against
38,899 for FullFuel. With 32 it refreshed once. The predicted live bound
increased from 48 to 59 cells. For flat list fuel the incremental path
still worked well at zero allowance, taking 8,830 instructions against
106,452 for FullFuel.

On Fibonacci the tape grew from 19,233 to 31,473 instructions for
less than a 1% reduction in dispatch. The original step took just 654
instructions. Fuel accounting alone cannot close that gap. Next, test
which state fields the body and continuation actually use. Start with
loops that only forward a value or take successive tails. Measure the
cost of preserving a child description against rebuilding it, and
check peak occupancy before carrying more data on every iteration.

## Verification

The [driver](RepeatStudy.hs) checked 8,640 serialized comparisons across
four modes and three capacity and allowance settings. Cases cover zero
fuel, immediate and late exit, exhaustion, conditional bodies, nested
loops, live parent values, wide numbers around word boundaries and a
transition from an ordinary pair to a compressed suffix. Two continuing
steps at fuel 2¹²⁸ required a three-word bank and four attempted cells.
Stopping immediately on that fuel required no decrement allocations.

The 104 benchmark rows include compiled [reverse](../test/cases/ok_local_rev.surface),
[GCD](../examples/gcd.surface), [sum](../examples/sumlist.surface) and
[Fibonacci](../test/cases/ok_fib.surface) steps. They compare the intrinsic
interpreter and flat arena with the Haskell dispatch and survivor models,
check bank and cell sufficiency, and verify success at the predicted
instruction limit and refusal one below. Small probes also run without
intrinsics. The study assumes valid annotated boundaries. It does not
establish physical host limits or general performance guarantees.

~~~sh
sh experiments/run-repeat-study.sh > /tmp/repeats.csv
diff -u experiments/RepeatStudy.csv /tmp/repeats.csv
sh experiments/run-repeat-study.sh pressure > /tmp/pressure.csv
diff -u experiments/RepeatPressure.csv /tmp/pressure.csv
sh experiments/run-repeat-study.sh space > /tmp/space.csv
diff -u experiments/RepeatSpace.csv /tmp/space.csv
sh experiments/run-repeat-study.sh timing > /tmp/timing.csv
~~~

The [loop state study](StateStudy.md) follows up on field demand and
child descriptions across iterations.
