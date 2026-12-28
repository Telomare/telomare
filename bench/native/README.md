# How far is native execution from hand-written C?

Run from the repository root on x86-64 Linux with Cabal, GCC and GNU ld.
The script builds the CLI, compiles each step to an object with the
default bundled compiler and links all variants to the same arena runtime.

```sh
bench/native/run.sh
```

Set `CPU` to an available logical CPU to pin the timed processes with
`taskset`. Set `SAMPLES=1` to include individual dispatch samples in
the order case, round, native, helpers, direct. Set `TELOMARE` to an
existing CLI or `COMPILER` to a trusted BuildMain to compare revisions.

## What the columns measure

All three dispatch functions receive the same arena session and staged
boundary, including sizes. They return the next state and output as an
arena pair. The [harness](bench.c) checks both values on every timed call.
The state starts at 7 for each independent dispatch. Inputs stay hot in
cache. The native compiler emits the same objects used by a C host.

* **Native** runs the generated code with its meter, tags and root maps.
* **Helpers** runs [hand-written C](kernels.c) using the runtime's binary
  arithmetic helper, including a quotient/remainder pair for `%`.
* **Direct** runs the same C source with machine arithmetic. Both C
  versions use the same tagged input layout, use the runtime to construct
  the final pair, and omit the meter. They assume valid inputs and
  sufficient space. All intermediates fit in immediate numerals.
  Both count length in a loop and use C recursion for the tree and Fibonacci.

Times are nanoseconds per dispatch including an indirect call, meter reset,
status and result checks. We run a warmup and 15 measured rounds, rotating
the three implementations. Each sample measures batches totalling at
least 8 ms. The batch size is common to all three implementations for a
given fixture. The harness checks the allocation count and restores the
free list between batches outside the timed interval. No dispatch needs
collection. `cells` and `C_cells` count fresh arena cells for native and
helper C respectively. Direct C allocates one result cell in every case.
Debits count native meter units. They do not measure CPU instructions.

The full-record comparison calls `nl_session_step_str` in a persistent
session, including parsing, sizing, result formatting, commit and collection.
It alternates native and direct C for 15 measured rounds after warmup.
These three steps preserve state. Process startup and external I/O are
excluded. The final call counts use a [separate instrumented link](calls.c)
to count calls from generated code into the runtime.

## Reusing tree folds across stream steps

[GrowingTree](GrowingTree.tel) prepends each input to the state and
reports the weights of the previous state and the input. Its ordinary
recursive function charges three per pair. The native compiler derives
`weight t = 3 * nodes t` and reads both sizes straight from the host.
[Tree](Tree.tel) has weight one, so the call disappears entirely.
The runtime already updates these summaries when committing a new state.
The C references in `run.sh` still traverse Tree, so this case now
compares two algorithms. Use [Subtree](Subtree.tel) to
exercise the recursive native traversal.
Neither program needs a new checkpoint format.

```sh
work=$(mktemp -d)
telomare build bench/native/GrowingTree.tel -o "$work"
printf '[7]\n0\n3\n' | "$work/GrowingTree.step" --state '[1,2,2]' --instructions 1
printf '[7]\n0\n3\n' | "$work/GrowingTree.cost" --state '[1,2,2]'
```

The results are `(24, 24)`, `(51, 0)`, and `(54, 9)`. Starting at eight
nodes, each update adds one link and the input's logical size. A run of
96 generated inputs matched direct evaluation and the earlier compiler.
The generator nested up to three pairs around numerals from zero to six.
Predicted and measured step debits agreed on each record. The total fell from 388,152 to 96.

For timings, start each process at `[1,2,2]` and send repeated lines of
`[7]`. These local x86-64 medians include process startup, pipes, parsing
and commit. The runs alternated compilers with the same arena runtime
for one warmup and seven timed trials.

| Records | Recursive step (ms) | Size-based step (ms) |
| ---: | ---: | ---: |
| 128 | 9.87 | 1.67 |
| 512 | 124.00 | 1.97 |

A single instruction debit bounds neither arithmetic on large numerals
nor host work. The [derivation](../../proofs/native-recursion.md#reusing-a-boundary-size)
requires a zero base and an additive contribution from each child.
For example, duplicating the left result makes the answer depend on
shape. For edits that only construct trees, an [ordered fold](#keeping-only-the-fold-result)
can instead use its result as the checkpoint.

### Weighing the updated state

[EditedTree](EditedTree.tel) reports the weight **after** adding the
input to the state. Each edit contributes three times the input size
plus three for the new link. The example prints 51, 54 and 66.

```sh
work=$(mktemp -d)
telomare build bench/native/EditedTree.tel -o "$work"
printf '[7]\n0\n3\n' | "$work/EditedTree.step" --state '[1,2,2]' --instructions 1
printf '[7]\n0\n3\n' | "$work/EditedTree.cost" --state '[1,2,2]'
```

With the same timing procedure as above, the baseline compiler already
recognized folds on incoming state and input. It still traversed the
new pair. Both versions matched the direct formula on 96 generated
records. Predicted and measured debits agreed on every record, totaling
388,344 before and 96 after tracking constructed sizes.

| Records | Traversing updated state (ms) | Using known sizes (ms) |
| ---: | ---: | ---: |
| 128 | 9.86 | 1.52 |
| 512 | 121.59 | 2.13 |

The simplest hand-written equivalent is
`step ((a,b),(s,i)) = (treeCons i s,3*(a+b+1))`. Both versions cost
one debit. The compiler emits `3*a + 3*b + 3`, which can allocate an
extra wide intermediate. With state and input both equal to `2^65`,
the generated forecast is `(1, 0, 21, 10)` and the hand-written version
gives `(1, 0, 19, 8)`. Tracking three coefficients bounds the number of
operations even when the same subtree occurs many times. It leaves
factoring common coefficients as a separate optimization.

## Reference run

These results predate [inline arithmetic](#inline-arithmetic) and boundary size reuse. The
benchmark-only wrapper now affects only calls that reach the helper.

Backend revision `b46725a`, Ryzen 9 9950X, logical CPU 4, GCC 16.2.0
with `-O3` for the harness and references and the usual `-O2` for the C
runtime. Each entry is the median in nanoseconds. The interquartile
range was below 1% of the median for every baseline native dispatch.
Ratios use the unrounded medians. These comparisons describe specific
inputs and algorithms. They establish no theoretical lower bound.

| Step and input | Native | Helpers | Direct | Native / direct | Native fresh cells |
| --- | ---: | ---: | ---: | ---: | ---: |
| CheckedCounter, 35 | 23.1 | 21.8 | 13.7 | 1.69× | 1 |
| Gcd, (10946, 6765) | 544 | 500 | 23.8 | 22.8× | 22 |
| SumList, 1,000 ones | 7,459 | 6,685 | 1,095 | 6.81× | 2 |
| Length, 1,000 ones | 34,832 | 6,668 | 908 | 38.4× | 2 |
| TailLength, 1,000 ones | 7,274 | 6,675 | 911 | 7.99× | 2 |
| Mix, 1,000 modular updates | 41,017 | 39,424 | 2,673 | 15.3× | 1,002 |
| Tree, 1,023 pairs in a perfect binary tree | 82,163 | 9,090 | 413 | 199× | 4,094 |
| Fib, 15 with both recursive calls | 77,250 | 12,715 | 353 | 219× | 3,946 |

A separate run of the [native forecasts](../../docs/execution.md#forecasting-a-native-step)
matched all eight native debit and fresh allocation counts. The forecast
allows overestimates of allocation. SumList and Mix both cost 1,003
debits, yet Mix takes 5.5× as long to dispatch.

| Full record | Native (ns) | Direct C (ns) | Native / direct |
| --- | ---: | ---: | ---: |
| Gcd | 666 | 154 | 4.32× |
| SumList | 30,679 | 24,316 | 1.26× |
| Length | 58,040 | 24,283 | 2.39× |

Both list programs spend about 23 µs per record outside dispatch in
this host. Changing only the emitted loop has limited effect on throughput
for text streams. Embedded applications can have a different balance.

## What explains the gaps?

1. **Arithmetic helpers.** Native SumList, Gcd and Mix took only 4–12%
   longer than C using the same arithmetic helpers. A [benchmark-only
   wrapper](words.c) handles immediate addition, monus, multiplication
   and comparisons, falling back to the runtime on overflow or other
   operands. It keeps the generated calls, debits and allocation counts.
   Native SumList dropped from 7.46 to 2.06 µs and TailLength from
   7.27 to 1.71 µs. Gcd stayed near 544 ns because it uses division.
2. **Result representation.** Gcd issued 19 divMod calls, Mix issued
   1,000. Both use only the remainder. The C control using the existing
   remainder helper dropped from 500 to 142 ns for Gcd and from 39.4 to
   21.1 µs for Mix. Helper C fresh cells fell from 20 and 1,000 to one
   each. This measures the opportunity in C. A compiler change would
   also need to update the native plan and forecast.
3. **Continuation work.** Length and [TailLength](TailLength.tel)
   deliver the same answer in two fresh cells. The accumulator version
   runs 4.8× faster. It avoids 2,001 equality calls, 1,000 calls to the
   tail projection helper and 999 calls to the pair constructor.
   Tree and Fib still issue 4,094 and 3,946 constructor calls respectively.
   Both make only one cross-function call into their recursive group.
4. **Optimizations in C.** GCC can inline recursive calls and turn some
   recursion into loops. The control build disables inlining of the two
   recursive C functions and uses `-fno-optimize-sibling-calls`. The
   native/direct ratios fall to 24.7× for Tree and 47.2× for Fib.
   The large baseline ratios depend on GCC and these regular, repeated
   inputs. The controls still show substantial headroom for lowering
   branching recursion. C uses its own stack and has no corresponding
   resource forecast or refusal checks.

The columns change several costs together. Their differences cannot
be added to infer an exact breakdown. These fixtures also exclude wide
arithmetic, memory pressure and large working sets.

## Inline arithmetic

We compared the compiler at `b46725a` and the
[inline emitter](../../docs/self-hosting.md#inline-arithmetic) on the
same machine, using the baseline link for each. The table shows median
nanoseconds per dispatch from consecutive runs. Other tests ran
concurrently. Cell counts and meter debits matched across both runs.

| Step | Previous | Inline | Speedup | Inline / direct C |
| --- | ---: | ---: | ---: | ---: |
| CheckedCounter | 23.6 | 16.8 | 1.41× | 1.20× |
| Gcd | 552 | 562 | 0.98× | 22.83× |
| SumList | 7,614 | 1,679 | 4.54× | 1.49× |
| Length | 35,814 | 25,247 | 1.42× | 27.05× |
| TailLength | 7,407 | 1,374 | 5.39× | 1.47× |
| Mix | 41,511 | 27,366 | 1.52× | 9.94× |
| Tree | 83,453 | 66,778 | 1.25× | 155.62× |
| Fib | 78,831 | 58,422 | 1.35× | 160.92× |

The instrumented link counted zero arithmetic helper calls for the
five inline operations across these inputs. The 19 divMod calls in Gcd
and 1,000 in Mix remained. For full records, SumList went from 31.38
to 25.33 µs, Length from 59.76 to 48.90 µs and Gcd stayed near 0.68 µs.

Compiling identical BuildMain sources with the two emitters increased
instruction bytes from 22,608,838 to 23,711,777 (4.9%). Each eligible
operation retains a fallback call alongside its inline instructions.

## Single-result division

We compared three versions of the generated code on the same machine.
All include the five inline operations above. The first produces the
division pair. The second calls the runtime's remainder helper. The
third also emits unsigned `DIV` for immediate operands with a nonzero
divisor. Each version ran the baseline link three times on CPU 4 with
the order rotated between runs. Times are median nanoseconds per
dispatch across all 45 samples. Other tests ran concurrently.

| Step | Pair | Remainder helper | Inline | Pair / inline | Inline / direct C |
| --- | ---: | ---: | ---: | ---: | ---: |
| Gcd | 574.1 | 189.4 | 63.7 | 9.01× | 2.56× |
| Mix | 28,294 | 7,903 | 2,989 | 9.47× | 1.07× |

Eliminating the pair saved most of the time. Inlining then gave a
further 2.97× on Gcd and 2.64× on Mix. The instrumented link confirmed
that the helper version issued 19 and 1,000 remainder calls respectively,
and the inline version issued zero arithmetic calls. Including record
processing, Gcd went from 692 to 168 ns (median of three run medians).

With initial state 7, both single-result versions allocated three fresh
cells per dispatch. The inline forecast and measured allocation agreed.
Gcd's forecast changed from `(22, 26, 22)` to `(22, 7, 3)` and Mix's
from `(1003, 1005, 1002)` to `(1003, 6, 3)`. The fields are instruction
debits, cell reserve and fresh cells. Both steps ran at the new limits
and refused one debit below them. These timings cover small remainders.
Wide operands still take the single-result helper path.

## Sharing quotient and remainder

[Split](Split.tel) runs 1,000 updates. Each adds the quotient and
remainder of the same dividend and a changing positive divisor. Direct
C uses `/` and `%`. Helper C requests one division pair per update.
The generated code keeps both results in separate locals in both builds.
Disassembly shows two `DIV` instructions per iteration before sharing
and one after. Mix uses only a remainder and serves as a control.

Median nanoseconds per dispatch across two 15-sample baseline runs per
version on CPU 4, reversing the order for the second run. Other tests
ran concurrently.

| Step | Separate | Shared | Speedup | Direct C in shared run | Shared / direct C |
| --- | ---: | ---: | ---: | ---: | ---: |
| Split | 4,501 | 3,194 | 1.41× | 2,926 | 1.09× |
| Mix | 3,029 | 3,007 | 1.01× | 2,774 | 1.08× |

Split used 1,003 debits and three fresh cells in both builds. The
improvement requires adjacent bindings with matching resident operands.
Wide values still use the two single-result helpers so the fallback
keeps its original allocation and refusal behavior.

## Allocation and continuation frames

We compared the compiler and runtime at `10d556a` with three changes.
Both columns ran the baseline link on CPU 4 of the same machine. Times
are median nanoseconds per dispatch. Debits and fresh cells match.

| Step | `10d556a` | Revised runtime | Revised runtime and emitter | Speedup |
| --- | ---: | ---: | ---: | ---: |
| Gcd | 128.6 | 57.4 | 54.8 | 2.3× |
| Length | 43,991 | 7,221 | 5,150 | 8.5× |
| Tree | 99,599 | 24,286 | 21,013 | 4.7× |
| Fib | 86,386 | 23,094 | 20,147 | 4.3× |

SumList, TailLength, Mix and Split allocate two or three cells per
dispatch. Their differences were within the variation between runs.

1. **Allocation context.** Every `nl_x86_cons` built a 64-byte record
   for a possible collection and copied it twice. The copies read
   16 bytes at a time what had just been written in smaller pieces,
   which defeats store forwarding. The context now fits in two registers
   and refers to extra roots by address. This accounts for most of the gain
   and requires no change to generated code.
2. **Numerals.** The emitter computes the predecessor of an immediate
   numeral inline, along with its successor in serial sessions. Length
   went from 2,002 calls to `cons` and `tail` per dispatch to two.
3. **Implied resume labels.** A group with one resume point and a saved
   field no longer pushes a tag.

The third change saves space. We searched for the smallest `--cells`
that completes one record of 1,000 ones with one worker. The forecast
columns show the reserve printed by `native-cost`.

| Step | Smallest arena before | After | Forecast before | After |
| --- | ---: | ---: | ---: | ---: |
| `inc (x:xs) = (x+1) : inc xs` | 3,000 | 2,000 | 8,006 | 6,006 |
| `foldr (\x a -> x + 2*a) 0` | 3,000 | 2,000 | 23,536 | 21,536 |

Both steps first apply `map (readNat 0)` to the input list. Tree and Fib
have two resume points and keep their tags.

Opening a session used to link every free cell, touching half of the
arena. A free cell now stores the distance from its successor to the next
free cell, so zeroed memory is already a valid list. SumList on input `0`
with `--cells 100000000` peaked at 765 MiB before and 14 MiB after.

Both compilers then read the same serialized request to compile the
BuildMain sources at `10d556a`, with 260 million cells. Times are the mean
of two runs, whose results differed by less than 2%.

| Workers | `10d556a` | Revised | Time saved |
| ---: | ---: | ---: | ---: |
| 1 | 43.6 s | 20.9 s | 52% |
| 4 | 44.6 s | 21.8 s | 51% |

Peak memory stayed at 5.2 GiB because this request fills the arena
before collecting. Instruction bytes for the compiler itself grew from
29.9 to 30.7 million (2.8%) with the inline sequences, and compiling with
the revised emitter takes 1.2% more debits.

## Counting without building the list

The [forecast checks](../../self-host/BuildCheck.hs) use state `7`
and input `[1,2,3,4,5,6,7,8]`. The callback follows the first child
once per unit of the input's logical size.

```haskell
spin 0 x = x
spin n x = spin (n-1) (firstTree x)
step ((_,n),(s,i)) = (s,length (map (spin n) (forest i)))
```

These are successful step debits with four workers. The earlier build
selected batches before publishing the map's result summary. The new
build simplifies the caller first.

| Expression | Earlier | New |
| --- | ---: | ---: |
| Length of the map, directly or through helpers | 400 | 11 |
| Sum of those lengths inside a recursive traversal of the input | 1841 | 71 |
| Emptiness test on the map | 390 | 1 |
| Length of the state forest appended to the input forest | 34 | 20 |
| Both the length and the mapped list escape | 400 | 400 |

The first case goes from three worker offers to zero and from 44 fresh
cells to two. Returning the list still requires computing every element.
Use `telomare optimizations` to inspect which calls remain and
`--parallel-stats` on the step to measure dispatch.

### Consuming the mapped elements

On the same input and state, count each child list and add the input
size to each count. Sum the resulting eight values.

```haskell
step ((_,n),(s,i)) = (s,sum (map (\x -> n + length (forest x)) (forest i)))
```

| Implementation | Result | Debits | Fresh cells | Batch offers |
| --- | ---: | ---: | ---: | ---: |
| Separate map and sum | 388 | 84 | 45 | 3 |
| Hand-written left fold | 388 | 63 | 12 | 0 |
| Compiler fusion | 388 | 63 | 11 | 0 |

The direct comparison used
`foldl (\a x -> a + (n + length (forest x))) 0 (forest i)`.
These are step counters with four workers. They do not establish a
wall-clock speedup. Returning the mapped list alongside the sum keeps
all three batch offers. A second regression uses subtraction in reversed
operand order to catch traversal or operand reversal.

### Composing maps and choosing batches

With the same state and input, let `sizes` be
`map (\x -> length (forest x)) (forest i)`. These measurements compare
the earlier single-primitive fold fusion with composed stages.

| Consumer | Debits before | Debits after | Fresh cells before | Fresh cells after |
| --- | ---: | ---: | ---: | ---: |
| `sum (map (\y -> n+y*2) sizes)` | 84 | 63 | 36 | 11 |
| `foldl (\a y -> if y < 4 then a+n else a*2+y) 3 sizes` | 84 | 63 | 37 | 12 |
| `map (\y -> n+y*2) sizes` | 92 | 74 | 44 | 43 |

The last case retains three batch offers. The first two remove the
intermediate lists and run serially.

To test the cost of always fusing into a fold, use a branching callback.

```haskell
fib 0 = 1
fib 1 = 1
fib n = fib (n-1) + fib (n-2)
step (_, (s,i)) = (s,sum (map (\x -> fib (length (forest x))) (forest i)))
```

Keeping the map separate raises the small example from 395 to 416
debits and from 18 to 44 fresh cells. For sixteen copies of 22, the
median elapsed time with four workers fell from 4.58 ms to 3.26 ms
in one local run. Both versions returned 458512. This comparison used
12 alternating runs per version including process startup, with other
builds running. The times illustrate the tradeoff and are too noisy
to establish a general threshold.

### Filtering without intermediate lists

On state `7` and input `[1,2,3,4,5,6,7,8]`, compare the previous
map and fold fusion with the same compiler extended to filters.

| Pipeline | Result | Debits before → after | Fresh cells before → after | Stack words before → after |
| --- | --- | ---: | ---: | ---: |
| Filter, map, sum | 186 | 91 → 81 | 20 → 15 | 8 → 0 |
| Map, two filters, ordered fold | 104 | 108 → 63 | 48 → 11 | 12 → 0 |
| Map, filter, return the list | `[1,2,3,4]` | 88 → 67 | 39 → 14 | 8 → 8 |
| Filter, length | 4 | 73 → 63 | 15 → 10 | 8 → 0 |

The [forecast checks](../../self-host/BuildCheck.hs) give the source
and exact budgets. The first list-producing implementation computed
the tail before testing the predicate. That used 16 stack words in the
third case because every element saved a frame. Moving the recursive
call into the arms allows rejected elements to transfer directly.
With input `[6,7]` both elements are rejected and stack use is zero.

### Stopping at the first result

Use the same state and input as above. Let `sizes` be
`map (\x -> length (forest x)) (forest i)` and `positive x = 0 < x`.
The table compares the previous compiler and Prelude with early exit
and the revised Prelude.

| Consumer | Debits before → after | Fresh cells before → after |
| --- | ---: | ---: |
| `any positive sizes` | 76 → 6 | 35 → 3 |
| `all positive sizes` | 84 → 63 | 35 → 10 |
| `find positive sizes` | 76 → 6 | 36 → 4 |
| `headMaybe sizes` | 74 → 5 | 37 → 4 |
| `headMaybe (filter (\x -> 2 < x) sizes)` | 69 → 17 | 19 → 6 |

The first match occurs immediately for `any` and `find`. The `all`
case traverses the whole input and saves the intermediate list.
As a check on the skipped suffix, both `any` and `find` still took
six debits on `[1,50000,50000]` with a ten-debit step budget.

### Bounded prefixes

On the same eight-element input and state, let `sizes` be
`map (\x -> length (forest x)) (forest i)` and `big x = 2 < x`.
Compare the previous search fusion with bounded prefix fusion.

| Expression | Result | Debits before → after | Fresh cells before → after |
| --- | --- | ---: | ---: |
| `sum (take 3 sizes)` | 6 | 87 → 18 | 41 → 6 |
| `sum (takeWhile (\x -> x < 4) sizes)` | 6 | 87 → 24 | 40 → 6 |
| `take 2 (filter big sizes)` | `[3,4]` | 75 → 27 | 20 → 9 |
| `filter big (take 2 sizes)` | `[]` | 84 → 12 | 39 → 5 |

The predicate must inspect the fourth element to determine where
the prefix ends. The fixed bound stops before calculating it.
The [forecast tests](../../self-host/BuildCheck.hs) also cover two
independent counts separated by a filter, zero counts, a prefix
shared with another consumer and exhaustion inside a search.

### Skipping prefixes

On the same input and state, use `small x = x < 3` and the mapped
lengths `sizes` from the preceding comparison. These are step counters
before and after adding `drop` and `dropWhile` to fusion.

| Expression | Result | Debits before → after | Fresh cells before → after |
| --- | --- | ---: | ---: |
| `sum (take 3 (drop 2 sizes))` | 12 | 83 → 26 | 38 → 7 |
| `sum (take 3 (dropWhile small sizes))` | 12 | 83 → 33 | 38 → 8 |
| `take 4 (dropWhile small sizes)` | `[3,4,5,6]` | 88 → 46 | 42 → 13 |
| `take 2 (drop 2 (filter big sizes))` | `[5,6]` | 79 → 44 | 22 → 12 |
| `drop 2 (drop 1 (forest i))` | `[4,5,6,7,8]` | 8 → 8 | 5 → 5 |

The last case already shares the suffix. Collecting it in a new loop
would allocate one link and save a continuation for each retained
element. The [forecast checks](../../self-host/BuildCheck.hs) also
apply a Fibonacci callback before `drop 2` and `take 1`. On
`[50000,50000,1,50000]` the step evaluates only the third callback
and uses 11 debits.

### Paired traversals

Use state `[2,5,1,4]` and input `[1,2,3,4,5,6,7,8]`. The dot product
multiplies the lengths of the two elements' forests and sums the
products. The filter accepts pairs whose first length is below five.

| Expression | Result | Debits before → after | Fresh cells before → after |
| --- | --- | ---: | ---: |
| Dot product using `zipWith` | 31 | 55 → 45 | 17 → 11 |
| Dot product folding over `zip` | 31 | 55 → 45 | 21 → 11 |
| `length (zip xs ys)` | 4 | 17 → 7 | 12 → 3 |
| `take 2 (filter small (zip xs ys))` | `[(2,1),(1,3)]` | 32 → 22 | 18 → 12 |
| Return the zipped list and its length | Four pairs and 4 | 17 → 17 | 13 → 13 |

Fusing the traversals alone brought the second row to 15 fresh cells.
Reapplying local simplification removed four temporary pairs. The
[forecast tests](../../self-host/BuildCheck.hs) check both dot products
against the same limits and exercise exhaustion of either input.

### Mapping the inputs to a zip

On the same state and input, map `length` of each element's forest
over each list before pairing. Compare the compiler with downstream
zip fusion alone against one that also fuses the input maps.

| Consumer | Result | Debits before → after | Fresh cells before → after |
| --- | --- | ---: | ---: |
| Sum the products | 31 | 112 → 45 | 53 → 11 |
| Return the pairs | `[(2,1),(5,2),(1,3),(4,4)]` | 116 → 49 | 61 → 19 |
| Find the first pair with left < right | `Just (1,3)` | 110 → 31 | 57 → 13 |

The first row now matches the direct dot product. The search stops
after three pairs, even though the right list has eight elements.
The separate maps could run in parallel batches. These counters
measure work and allocation, so they do not predict elapsed time
for expensive callbacks on multiple workers.

### Filtering the inputs to a zip

Keep the state and input above. Filter the state for elements with
forest length above two and the input for lengths above three. The
two retained lists start with `[5,4]` and `[4,5]` respectively.
Compare materializing the filtered inputs with advancing each cursor
independently.

| Consumer | Result | Debits before → after | Fresh cells before → after |
| --- | --- | ---: | ---: |
| Return the pairs | `[(5,4),(4,5)]` | 102 → 57 | 28 → 16 |
| Sum the products of the lengths | 40 | 126 → 81 | 28 → 16 |
| Take the first pair | `[(5,4)]` | 100 → 38 | 27 → 12 |
| Count the pairs | 2 | 100 → 55 | 24 → 12 |

The [forecast tests](../../self-host/BuildCheck.hs) also use state
`[120]`. The first predicate measures that head once while the second
input rejects three elements. The whole step takes 148 debits.
Retesting the waiting head on each retry would add three traversals
of 120 links.

### Composing input pipelines

Map each element to its forest length before filtering with the same
thresholds. Compare the preceding compiler, which could absorb one
filter per cursor, with the compiler that also absorbs earlier stages.

| Consumer | Result | Debits before → after | Fresh cells before → after |
| --- | --- | ---: | ---: |
| Return the pairs | `[(5,4),(4,5)]` | 111 → 57 | 47 → 16 |
| Sum the products | 40 | 109 → 55 | 43 → 12 |
| Take the first pair | `[(5,4)]` | 109 → 38 | 46 → 12 |
| Find the first pair with left < right | `Just (4,5)` | 108 → 54 | 46 → 15 |
| Take two after the left filter and four before the right filter | `[(5,4)]` | 64 → 38 | 23 → 13 |

With state `[120]` the mapped version also takes 148 debits because
the loop retains the computed length on retries. Hidden arguments
can cost space even when little work is done. For example, zipping
`take 0` of the state filtered for lengths above zero with the input
filtered for lengths above one took 5 → 3 debits and 3 → 4 fresh cells.

### Fusion across intervening computations

Use state `[2,5,1,4]` and input `[1,2,3,4,5,6,7,8]`. Compare matching
adjacent operations with following single-use register dependencies.
The first two programs build both lists before consuming either one.

| Program | Result | Debits before → after | Fresh cells before → after |
| --- | --- | ---: | ---: |
| Map both lists to forest lengths and sum each | `(12,36)` | 122 → 89 | 56 → 16 |
| Filter both lists for lengths above two and count each | `(2,6)` | 109 → 89 | 26 → 16 |
| Interleaved filters and zip with a later capture | 174 | 142 → 60 | 66 → 14 |
| Read the first mapped value under two checks | 1 | 74 → 5 | 34 → 3 |
| Two decision arms use the same map | 502 | 84 → 84 | 36 → 36 |

The zip sums `x*y+k`, where `x` and `y` are lengths below five on the
left and above two on the right. The program computes `k` from the
state's length and the input size after producing both filtered lists.
The [forecast checks](../../self-host/BuildCheck.hs) also cover a
capture computed by a decision and a list used both in a branch and
in its continuation. The last row keeps the original shared map.

### Sharing one traversal between folds

For state `[2,5,1,4]` and input `[1,2,3,4,5,6,7,8]`, let `ys` be
the input mapped to forest lengths and `small` the elements of `ys`
below five. Compare the single-use dependency pass alone with pairing
independent folds before that pass.

| Expression | Result | Debits before → after | Fresh cells before → after |
| --- | --- | ---: | ---: |
| `(sum ys,product ys)` | `(36,40320)` | 94 → 63 | 39 → 13 |
| `(sum small,product small)` | `(10,24)` | 79 → 63 | 19 → 13 |
| `(sum small,length small)` | `(10,4)` | 79 → 63 | 18 → 11 |
| `((sum ys,product ys),ys)` | Both results and the list | 94 → 84 | 40 → 39 |
| Second fold seeded by `sum ys` | 9718 | 94 → 94 | 38 → 38 |

The last fold updates `a` with `a*2+x`. It must start after the
sum completes. Returning `ys` still requires the list, but the two
consumers can share one traversal. The [forecast tests](../../self-host/BuildCheck.hs)
also use distinct seeds for the same function and combine folds after
a zip or slice.

Grouping all eligible folds before looking for a single use can remove
a shared map that survived pairwise fusion. With the same state and
input, the following measurements compare those two strategies.

| Expression | Debits, pairs → groups | Fresh cells, pairs → groups |
| --- | ---: | ---: |
| `(sum small,product small,length small)` | 79 → 63 | 21 → 14 |
| `((sum ys,product ys),(c,d))` | 94 → 63 | 45 → 20 |

Here `c = foldl (\a x -> a*2+x) 3 ys` and
`d = foldl (\a x -> a+x*2) 7 ys`. The second result has a different
shape from the loop's flat tuple. In this version repacking has a fixed
cost. On empty input that example used 11 fresh cells with grouping
and 10 with pairs. Computing the result at exit lowers this to 8.
Separate calls could run in parallel, so the saved work does not
establish a wall-clock speedup on multiple workers.

### Sharing a traversal with searches

Use the same state, input, `ys` and `small` as above. Let `above k` test
whether the element exceeds `k`, and `below k` whether it is smaller.
Compare the version that groups only reductions with the version that
also carries searches.

| Expression | Debits before → after | Fresh cells before → after |
| --- | ---: | ---: |
| `(sum ys,any (above 2) ys)` | 88 → 63 | 38 → 12 |
| `(all (below 3) ys,sum ys)` | 88 → 63 | 37 → 11 |
| `(find (above 2) ys,sum ys,find (above 5) ys)` | 95 → 63 | 42 → 16 |
| `(find (above 2) small,length small,all (below 3) small)` | 81 → 63 | 20 → 15 |
| `(all (below 3) ys,any (above 2) ys)` | 82 → 82 | 36 → 36 |

In this version the final row still uses separate calls. Both searches
can stop on the third element. To check that a grouped search skips later tests,
the [native regression](../../self-host/BuildCheck.hs) sums the lengths
`[1,18,19]` while checking `any (\x -> 0 < fib x)`. With both Fibonacci
base cases equal to one, the first predicate succeeds. The sum is 38
and the whole step takes 52 debits, including just two for `fib 1`.
The search saves one tagged answer per hit. This and the final tuple
can increase allocation on short inputs.

### Stopping a group of searches

Using the same inputs and predicates, compare separate searches with
one loop that stops after the last answer. Let `fs` map each forest
length through the recursive Fibonacci function above.

| Expression | Debits before → after | Fresh cells before → after |
| --- | ---: | ---: |
| `(all (below 3) ys,any (above 2) ys)` | 82 → 18 | 36 → 7 |
| `(find (above 1) ys,find (above 4) ys)` | 83 → 33 | 39 → 12 |
| `(any (above 0) fs,find (above 1) fs)` | 411 → 20 | 46 → 10 |
| `((any (above 2) ys,find (above 4) ys),ys)` | 84 → 81 | 39 → 41 |

The Fibonacci example needs just two mapped elements. On both `[1,2]`
and `[1,2,30,31]` it takes 20 debits and 10 fresh cells. A full
parallel map would evaluate the expensive suffix. A late answer can
instead favor parallel evaluation. These counts measure work and
allocation, with no wall-clock comparison.

The last program returns the list as well. Both versions must build
it, so sharing saves only three debits and costs two additional cells
for the tagged answers.

### Computing the result at loop exit

Compare the same grouped loops before and after moving the caller's
result calculation to the exit. For the eight-element input above, let
`a = sum ys`, `b = product ys`, and use `c` and `d` from the four-fold
example. The measured debit count was unchanged in each row.

| Result | Debits | Fresh cells before → after |
| --- | ---: | ---: |
| `(a,b)` | 63 | 13 → 13 |
| `a+b` | 63 | 12 → 11 |
| `((a,b),(c,d))` | 63 | 20 → 17 |
| `(a+b)*(c+d)` | 63 | 17 → 14 |
| `(sum small + product small)*length small` | 63 | 14 → 12 |
| `(sum ys + product ys,sum zs * product zs)` | 89 | 22 → 20 |

Here `zs` contains the forest lengths from the state. In the final
row the compiler schedules all four calls before the two arithmetic
operations. Following uses across the second group saves both temporary
pairs. A scan that required adjacent arithmetic saved neither.
The [regression cases](../../self-host/BuildCheck.hs) also cover a
branch that still needs the original answers. Such a caller retains
the tuple. These savings are per invocation, independent of input
length, and specialized exits can increase executable size.

Two interleaved groups that each return a sum and product illustrate
why the compiler checks for the standard tuple after skipping unrelated
operations. Generating a private copy of the same loop increased the
x86-64 forecast executable from 128,248 to 148,768 bytes. Sharing the
loop restored the original size and retained the reduction from 24 to
22 fresh cells. The [query tests](../../self-host/BuildCheck.hs) check
both reuse of a tuple loop and separation of distinct arithmetic exits.

### Selecting fields of a result

Compare the compiler with fused loop exits against the same compiler
with result demand enabled. Use state `[2,5,1,4]`, input
`[1,2,3,4,5,6,7,8]` and one worker. Set `n = length (forest i)` and
use Fibonacci numbers starting at 1 and 1. The recursive example is

```telomare
stats 0 = (0,1)
stats n = let p = stats (n-1) in (fst p+1,snd p+fib n)
```

| Output | Debits before → after | Fresh cells before → after |
| --- | ---: | ---: |
| `fst (stats n)` | 361 → 29 | 19 → 3 |
| `let p = stats n in (fst p,p)` | 361 → 361 | 20 → 20 |
| `fst (if n < 3 then (n+1,fib n) else (n+2,fib (n+1)))` | 229 → 11 | 4 → 2 |

The first example removes the Fibonacci calls and the pairs built on
return. The second needs the full value. In a control with a direct
nonrecursive definition `stats n = (n+1,fib n)`, inlining and local
simplification already remove the unused work. The final row shows
where the decision prevents that local simplification. The
[native tests](../../self-host/BuildCheck.hs) also check an update
that needs both fields and a nested result read across different arms.

Cloning large routines can cost more code than it saves. For the same
BuildMain sources on x86-64, local decisions alone emitted 36,148,535
bytes. Unrestricted function variants emitted 40,143,088 bytes.
Requiring each variant to shrink the original body by at least a
quarter gave the same size as local decisions alone. Limiting each
variant to 64 bindings and decisions gave 36,107,054 bytes and kept
four variants. These measurements use the compiler's reported code
size before linking. The cap is a heuristic for individual routines,
so total growth still depends on how many layouts callers request.

### Selecting fields through wrappers

With the same `stats`, state, input and worker count, compare direct
result selection with demand propagated through calls. Recursive
wrappers keep the calls visible after ordinary inlining.

```telomare
wrap 0 n = stats n
wrap k n = wrap (k-1) n
outer 0 n = wrap 1 n
outer k n = outer (k-1) n
```

| Output | Debits before → after | Fresh cells before → after |
| --- | ---: | ---: |
| `fst (outer 2 n)` | 368 → 36 | 23 → 7 |
| `(fst (outer 2 n),fst (wrap 1 n),fst (stats n))` | 739 → 75 | 45 → 13 |
| `let p = outer 2 n in (fst p,p)` | 368 → 368 | 24 → 24 |
| `fst (if n < 3 then stats n else wrap 2 (n+1))` | 585 → 35 | 23 → 5 |

The first two rows reuse one layout per function. The third returns
the entire pair, so the Fibonacci work is still required. Changing
the base of `wrap` to `let p = stats n in (snd p,fst p+2)` and asking
for `snd (wrap 2 n)` reduced debits from 365 to 33 and fresh cells
from 21 to 5. That case requires a different selection in the callee.

### Selecting argument fields

Use the same one-worker setup, `n = 8` and Fibonacci definition.
Compare result propagation alone with the additional argument pass.
Each example calls `use 2` with the indicated arguments. Write
`x = (n+1,fib n)` and `y = (fib (n+1),n+2)`. The first two examples
pass the argument through unchanged until the base case.

| Base case and update | Debits before → after | Fresh cells before → after |
| --- | ---: | ---: |
| `fst p` on `x` | 149 → 15 | 6 → 4 |
| `fst p + fst (snd p)` on `(n+1,(n+2,fib n))` | 149 → 15 | 7 → 5 |
| `fst p` on `x`, advancing `(fst p+1,snd p+1)` | 149 → 15 | 8 → 4 |
| `fst p` on `x`, advancing `(fst p+snd p,snd p+1)` | 149 → 149 | 8 → 8 |
| `fst p` on `x y`, advancing `(fst p+snd q,snd p) q` | 367 → 15 | 11 → 5 |

The final row needs a field of `q` only during recursion. Treating
every parameter missing from the first round as fully demanded left
233 debits and 7 fresh cells. Starting with absent fields lets the
second round discover the use of `snd q` and discard `fib (n+1)`.

In a separate test, the base case returned the first field of the
first argument and each step rotated all pair arguments by one slot.
Seven pairs reached coverage in eight rounds and reduced fresh cells
from 17 to 10. With eight pairs the compiler kept the original layout
and both versions used 19 fresh cells.

### Propagating demand between calls

Compare separate result and argument passes with the compiler that
feeds new argument projections back into result selection. Use the
same state, one worker, `n = 8` and Fibonacci numbers starting at 1
and 1. Here the first component of `stats` also starts at 1.

```telomare
stats 0 = (1,1)
stats k = let p = stats (k-1) in (fst p+1,snd p+fib k)
use 0 p = fst p
use k p = use (k-1) p
change 0 p = (fst p+2,snd p+1)
change k p = change (k-1) p
```

| Output | Debits before → after | Fresh cells before → after |
| --- | ---: | ---: |
| `use 2 (stats n)` | 365 → 33 | 22 → 5 |
| `use 2 (change 1 (change 2 (stats n)))` | 372 → 40 | 28 → 9 |
| `let p = stats n in use 2 p + use 1 p` | 368 → 36 | 24 → 7 |
| `let p = stats n in (use 2 p,p)` | 365 → 365 | 23 → 23 |

Running the pass once misses the producer behind `change`. Selecting
its first result exposes the demand on its argument in the next
round. With seven intervening calls to `change 1`, work fell from
386 to 54 debits. With eight, the compiler reached the round limit.
It still reduced fresh cells from 46 to 38, while work stayed at 389
debits. In both cases the outputs matched.

The final rewrite of recursive arguments matters too. Replace the
second equation of `use` with `use k p = use (k-1) (stats (fst p))`.
For `use 1 (n,0)`, handling only calls between routines left all 364
debits. Processing the recursive update reduced that to 32.

### Local demand worklist

Use the same program and input as above, nesting `change 1` between
`stats n` and `use 2`. Compare eight whole-program rounds with a
worklist that revisits the caller after processing its new dependencies.

| Intermediate calls | Execution debits before → after | Fresh cells before → after |
| ---: | ---: | ---: |
| 8 | 389 → 57 | 38 → 21 |
| 12 | 401 → 69 | 50 → 29 |
| 24 | 437 → 105 | 86 → 53 |
| 63 | 554 → 222 | 203 → 131 |
| 64 | 557 → 557 | 206 → 150 |

Each intermediate call here takes a visit to the caller and one to
its new variant. With 64 calls the 128 visits run out before reaching
`stats`. Finishing pending conversions still removes intermediate pairs.
An earlier experiment discarded the whole request on exhaustion. At
63 calls it used 554 debits and 211 fresh cells, losing even the gains
from the old eight rounds.

To measure compilation work, run the native compiler for a paired
`build` request with `--jobs 1 --parallel-stats` and 16 million compiler
cells. Both compiler executables were built by the previous compiler.
For the wider program add 40 independent terms `fI n n` to the step
output, with `fI 0 a = a` and `fI k a = fI (k-1) (a+C)` for distinct
constants C from 1 through 40. The table gives compiler debits for
the entire request, including verification and native emission.

| Intermediate calls | Independent terms | Whole-program rounds | Worklist |
| ---: | ---: | ---: | ---: |
| 0 | 0 | 6,956,295 | 6,954,480 |
| 0 | 40 | 17,106,093 | 17,089,564 |
| 7 | 0 | 7,723,239 | 7,696,696 |
| 7 | 40 | 18,191,094 | 18,058,921 |
| 24 | 0 | 8,895,538 | 9,579,899 |
| 24 | 40 | 19,677,875 | 20,523,499 |

At seven calls both strategies reach the producer. The worklist saves
26,543 compiler debits on the small program and 132,173 with the extra
terms. At 24 calls it spends more because it continues specializing
after the old limit. These counts measure compiler work. Elapsed time can vary.

### Sharing result variants across input layouts

Repeat the worklist experiment above. Previously, once the first
`change` variant narrowed its pair argument to a scalar, each new
request for the same result built another copy. Sharing that variant
requires selecting the scalar at each new call. Both versions retain
the 128-visit limit. The table shows compiler debits for the paired
build, using the previous worklist compiler to build the new compiler.

| Intermediate calls | Independent terms | Separate copies | Shared routine |
| ---: | ---: | ---: | ---: |
| 0 | 0 | 6,954,480 | 6,954,489 |
| 0 | 40 | 17,089,564 | 17,089,573 |
| 7 | 0 | 7,696,696 | 7,135,145 |
| 7 | 40 | 18,058,921 | 17,496,334 |
| 24 | 0 | 9,579,899 | 7,425,639 |
| 24 | 40 | 20,523,499 | 18,366,880 |

At 24 calls without extra terms, the native step executable shrinks
from 87,888 to 66,488 bytes and the forecast executable from 538,848
to 214,344 bytes. Execution still takes 105 debits. At 64 calls the
saved visits let the compiler reach `stats`, reducing execution from
557 to 225 debits. It still reaches the producer at 126 calls (411
debits). At 127 the fallback finishes outstanding conversions and
leaves the producer intact (746 debits, 276 fresh cells).

### Charging for generated code

Compare the shared worklist above, the same compiler with its visit
limit doubled, and the [size and savings policy](../../docs/self-hosting.md#executable-optimization).
Build both candidates with the shared worklist compiler. Use the same
paired build measurement with one worker and 16 million cells. Rerun
all three with the same source bundle and host. The table gives
compiler debits, including the prelude.

| Program | 128 visits | 256 visits | Size and savings |
| --- | ---: | ---: | ---: |
| 24 intermediate calls | 7,465,906 | 7,465,906 | 7,466,298 |
| 160 intermediate calls | 15,398,896 | 15,157,562 | 15,158,498 |
| 240 intermediate calls | 22,330,321 | 24,499,232 | 24,500,486 |
| 256 intermediate calls | 23,986,814 | 27,597,040 | 27,344,713 |
| Four stages, short second field | 11,030,215 | 11,030,215 | 9,253,082 |
| Four stages, long second field | 13,258,696 | 13,258,696 | 13,259,946 |
| Six stages, short second field | 13,391,994 | 13,391,994 | 10,773,731 |

At 240 calls both candidates produce identical binaries and reach
`stats`. Spending about 10% more compiler debits than the old limit
reduces execution from 1,085 to 753 debits and from 615 to 485 fresh
cells. At 256 calls all three miss `stats` and execution takes 1,133
debits. The new policy uses 544 fresh cells there, compared with 663
for the original and 535 for the doubled limit.

For the stage experiment, keep `use` and replace the chain with
independent functions numbered from zero. Each has the following
shape, adding the stage number plus one twenty times in the first
field. Use `snd p` for the short second field and add one twenty
times to it for the long field. Include both calls for each stage
in the output tuple, so the original routine is still needed.

```telomare
stage0 0 p = (fst p+1+1+1+1+1+1+1+1+1+1+1+1+1+1+1+1+1+1+1+1,snd p)
stage0 k p = stage0 (k-1) p
-- Output for this stage
-- (use 2 (stage0 1 (n+1,n+2)),stage0 2 (n+3,n+4))
```

Both fixed limits generate all four variants in both cases. With
short second fields, declining the batch shrinks the step executable
from 87,208 to 74,760 bytes and the forecast executable from 669,240
to 423,320 bytes. Execution still costs 55 debits but allocates 49
fresh cells instead of 41. With long second fields the estimated
savings justify all four variants. Both candidates then emit identical
binaries. These measurements motivate charging for duplication and
crediting removed bindings. Static counts can overestimate savings
when the backend folds arithmetic or an expensive arm rarely runs.

### Choosing specializations individually

Use the same build protocol and rerun the previous compiler alongside
one that accepts each result request and its dependencies separately.
In the four-stage example with short second fields, three variants fit.
The old policy discarded all four. Partial acceptance raises compiler
debits from 9,224,767 to 10,559,210 and increases the forecast binary
from 423,320 to 607,760 bytes. Both versions take 55 execution debits.
Fresh cells fall from 49 to 43. When the second fields are long, all
four variants fit and the compiler counts differ by only 20 debits.

To test whether a rejected request blocks a later one, use the first
three short stages above. Append two more results to the tuple, first
`use 2 (big 1 (n,3))` and then `use 2 (stats n)`. Define `big` like
`stage0` with 49 increments. Use the earlier `stats` whose second field
includes `fib k`. For a dependency test, replace the call to `big` with
`use 2 (wrap 1 (n,3))` followed by `use 2 (change 1 (n+5,4))`.
Define `wrap 0 p = change 1 p` and have its recursive step pass
`(fst p+48,snd p)`, writing the addition as 48 successive increments.

| Extra requests | Compiler debits before → after | Execution debits before → after | Fresh cells before → after |
| --- | ---: | ---: | ---: |
| Large routine then producer | 11,144,723 → 11,813,182 | 405 → 73 | 65 → 42 |
| Producer then large routine | 11,145,914 → 11,813,998 | 405 → 73 | 65 → 42 |
| Wrapper, helper, producer | 11,029,818 → 11,774,345 | 415 → 83 | 75 → 50 |

The rejected wrapper gives back the charge for its provisional helper.
The later call to `change` can then request the helper independently.
Stopping at the first refusal would miss the producer in the first
and third rows.

Order can still matter when an earlier request succeeds. Keep just the
three short stages and `use 2 (stats n)`, varying each stage from 21 to
26 additions. With 23 additions, putting the producer first takes 66
execution debits and putting it last takes 398. The three stages fit
by themselves and leave too little for the producer. With 24 additions
the third stage is refused, leaving enough for the producer in either
order. This is a counterexample to treating rewrite order as a ranking
of expected benefit.

### Prioritizing call elimination

Repeat the ordering experiment above with the same paired build and
one compiler worker. Compare rewrite order with one retry that reserves
room for a request that removes a call. As a simpler control, raise the
initial allowance from 128 to 134 while keeping the overall ceiling at
256. Six units pay for one more retained addition in each of the three
stages when those additions have no offsetting savings.

| Additions per stage, producer last | Rewrite order | Six extra units | Priority retry |
| --- | ---: | ---: | ---: |
| 22 | 66 | 66 | 66 |
| 23 | 398 | 66 | 66 |
| 24 | 66 | 398 | 66 |
| 25 | 66 | 66 | 66 |

Entries are execution debits. Raising the allowance moves the slowdown
one row down. With the retry, every width from 21 through 26 takes 66
debits with the producer first or last. At width 23 both orders also
allocate 37 fresh cells. The later producer now drops the invocation
of `fib` inside `stats`.

For two more cases at width 24, replace the final `use 2 (stats n)`
with either two tuple entries, `use 2 (stats n),use 1 (stats (n+2))`,
or one conditional, `use 2 (if n < 4 then stats n else stats (n+1))`.

| Program | Compiler debits before → after | Execution debits before → after |
| --- | ---: | ---: |
| 23 additions, producer first | 10,269,700 → 10,269,186 | 66 → 66 |
| 23 additions, producer last | 11,452,299 → 10,279,526 | 398 → 66 |
| Two entries | 11,661,467 → 10,467,006 | 1,327 → 91 |
| Conditional | 11,634,435 → 10,441,010 | 618 → 68 |

In the two-entry case both calls share the producer, so only the
first new definition contributes to cost and savings. In the conditional,
discarding the failed arm's cost estimate along with its provisional
code prevented the retry and left execution at 618 debits. Keeping
just the estimate lets the compiler reconsider both arms together.

The extra scan can add compiler work. The paired counts include the
effect of changing the generated step and forecast. On the earlier
24-call chain with 40 independent terms, which needs no priority
retry, compiler work changed from 18,392,979 to 18,392,574 debits.

### Competing recursive calls

Keep the three stages and `stats` from the ordering experiment. Give
stage zero 24 additions and the other two 23 each. Replace the second
field of each stage by `cheap 1 (snd p)`. Each projected routine now
drops one call. The stages can drop one iteration of a loop, while
`stats` can drop the `fib k` computation on every recursive step.

```telomare
cheap 0 x = x
cheap k x = cheap (k-1) (x*2)
```

For the choice case, replace the step with
`cheap k x = if x < 3 then cheap (k-1) (x+2) else cheap (k-1) (x*2)`.
Compare counting every removed call equally, giving priority to a
callee with multiple self-call sites anywhere in its body, and giving
priority to one with multiple self-calls on a single path. Use the
same total allowance and at most one retry in each version.

| Eight input items | Equal priority | Count sites | Count on a path |
| --- | ---: | ---: | ---: |
| Loop, producer last | 407 | 78 | 78 |
| Choice, producer last | 407 | 407 | 78 |
| Choice, producer first | 78 | 78 | 78 |

The columns give execution debits. The two arms of the choice are
mutually exclusive. Counting sites across both arms gives `cheap`
the same priority as `fib`. With the path test the late producer
also reduces maximum depth from 16 to 1 and fresh cells from 58 to
45. In the paired build with one worker, compiler debits fall from
11,835,074 to 10,664,528 for the late choice. The early choice goes
from 10,652,519 to 10,653,480. On the 24-call chain with 40 unrelated
terms the compiler spends 505 additional debits out of 18,396,091.

The compiler does not know the runtime input size. With the producer
last and the simple loop, the empty input reaches the base case
immediately. Preserving a `cheap` call then raises execution from 51
to 54 debits. At one item the change is 56 to 57, at two items 65 to
60, and at ten items 985 to 84. This is a profitability heuristic.
The actual step and forecast still use the same selected program.

## Comparing lists with small numbers

A list compares with a number by its length. The runtime used to measure
both spines before comparing them, so testing a long list against a small
tag cost a walk over the list that no debit recorded. On the self-build
request above, 46 million `==` tests walked 1.8 billion links and took 14%
of the samples in a one-worker profile. `==` and `<` now stop at the end of
the shorter spine. Only an operand whose length needs a limb still takes
the full walk.

Each time is the mean of two runs on that request, using the compiler at
`21acc07` and the same compiler linked with the new runtime. The replies
matched byte for byte.

| Workers | Full walk | Early exit | Time saved |
| ---: | ---: | ---: | ---: |
| 1 | 20.7 s | 18.4 s | 11% |
| 4 | 22.0 s | 19.4 s | 12% |

## A separate continuation stack

A pending call used to be a linked list of arena cells. Now each job has a
contiguous [stack](../../proofs/native-recursion.md#the-continuation-stack).
A frame holds the fields its resume block reads and a label. Consecutive
frames with the same label and only zero fields share one word. Generated
code also checks inline whether any worker is idle, instead of calling
the scheduler twice at every fork. The baseline is `146f7ab`.

These runs used a Ryzen 7 7840HS, not the Ryzen 9 of the reference runs.
Its logical CPUs come in pairs on one core, so the parallel runs were
pinned to CPUs 8, 10, 12 and 14. CPUs 4-7 are only two cores here. Times
are medians, in microseconds per dispatch, then milliseconds per record.

| Step | Baseline | Stack | Fresh cells before | After |
| --- | ---: | ---: | ---: | ---: |
| Tree, 1,023 pairs | 20.3 | 9.9 | 4,094 | 2 |
| Fib, 15 | 19.6 | 9.1 | 3,946 | 2 |
| Length, 1,000 | 4.9 | 4.4 | 2 | 2 |

| Record | Baseline, 1 worker | 4 workers | Stack, 1 worker | 4 workers |
| --- | ---: | ---: | ---: | ---: |
| Fib, 32 | 91.0 | 70.8 | 31.4 | 12.6 |
| FibBatches, 48 | 9.09 | 11.4 | 3.86 | 1.82 |
| MapFib, 28 | 124 | 106 | 46.4 | 21.7 |
| Tree, numeral 100,000 | 1.89 | 2.58 | 0.98 | 1.41 |
| MapCalls, 1,000,000 | 13.8 | 3.70 | 13.8 | 3.68 |

The self-build takes 13% less time with one worker and 11% less with four.

**Runs of zeros.** Our first version stored every frame in full. Counting
the numeral 100,000 as a tree then needed about 200,000 words, where the
arena had needed 3 cells. With counted runs it takes 3 words at any size.
The test for zeros costs time in programs that never benefit. FibBatches
and MapFib took 3.60 and 41.9 ms without it, so it adds 7% and 11%. Placing the rare paths out of line keeps the cost that low.
Without that, call-heavy steps slowed by up to 22%.

**Space per worker.** A stolen task starts with an empty stack and runs a
subtree of the serial call tree, so it never needs more stack than the
serial run. We searched for the smallest `--stack` that completes each of
23 records serially, then gave each of four workers exactly that much. All
437 runs finished with the right answer and no retry or serial finish,
including 92 with sanitizers. They stole 7,373 tasks.

**Remaining cost.** A chain with nothing worth sharing still runs about
45% slower with several workers. Idle workers make every fork ask the
scheduler. The baseline has the same problem.

## Parallel records

Run `python3 bench/native/parallel.py` from the repository root. Set
`TELOMARE` or `COMPILER` as above. The script starts one persistent
process per worker count, rotates the order, checks every output and
times a complete input/output exchange. Subtree and Fib use one million
cells. FibBatches uses 110,000. The script prints
scheduling counters from a separate run. Each median
uses 15 records after three warm-ups.

The original Tree timings below predate boundary size reuse. The script
now uses [Subtree](Subtree.tel) to keep the traversal.
On a Ryzen 9 9950X pinned to CPUs 4–7, the median of three such runs
gave these times in milliseconds per record.

| Step and input | 1 worker | 2 workers | 4 workers |
| --- | ---: | ---: | ---: |
| Tree, balanced with 16,383 pairs | 1.572 | 1.562 | 1.463 |
| Tree, numeral 16,383 | 1.490 | 1.544 | 1.544 |
| Fib, 25 | 7.188 | 4.777 | 3.726 |
| FibBatches, 48 | 23.407 | 16.602 | 16.242 |

Fibonacci reached 1.93× speedup. The balanced tree gained little after
including parsing, staging and collection. The chain offered no work.
For smaller inputs the [span forecast](../../docs/execution.md#reading-the-parallel-forecast)
makes the shape difference visible. A balanced 1,023-pair tree and the
numeral 1,023 both cost 4,095 debits and expose 1,023 pairs of calls.
Their ideal spans are 23 and 2,049 respectively. A high fork count alone
is a poor admission rule.

For ordinary pairs the scheduler samples both operand vectors, following at most seven
pair links per operand. It requires remaining credits, two free regions
and a task slot. An early run compiling Tree with BuildMain exposed
67,927 offers in 8,603,522 debits. Backing off for 2,048 local debits
after a withdrawn offer or a steal of fewer than 1,024 debits reduced
that to 4,697 offers in one run. Compiling still took 425 ms with four
workers versus 411 ms with one. Counts depend on when workers wake.

### Reclaiming cells between forks

These measurements predate the [separate stack](#a-separate-continuation-stack).
FibBatches now allocates 98 cells per record and no longer collects.

[FibBatches](FibBatches.tel) runs 48 pairs of Fibonacci calls per
record. It allocates 1,605,218 cells in an arena of 110,000. In a
separate three-round comparison with the same generated object, the
median times on four workers were 25.317 ms with a whole-record retry,
23.916 ms when switching to serial execution at the first collection
and 13.546 ms with reclamation between forks. The latter ran through
15 collections without abandoning any work. The corresponding
one-worker median was 22.975 ms. Other tests ran concurrently during
the table measurements. Timing varies with load and worker wakeups.

The original four-worker self-build exhausted 240 million cells after 114,823,222
debits and took 46 seconds including its retry. Collecting only between
forks postponed exhaustion to 449,251,221 debits, making the retry more
expensive. Finishing in place lets the caller keep the completed prefix.

At the first collection opportunity the compiler transferred about
2.15 million debits across 46,211 offers. That scheduler finished
serially if at least 64 offers averaged fewer than 256 joined worker
debits each. Using the same runtime to compile BuildMain to an object
took 41.0 seconds with four workers and 39.1 seconds with one. Both
produced byte-identical objects with no retry. Cheap initial calls
could prevent more profitable work later in the record.

### Ordered maps and the compiler self-build

The current scheduler backs off per target. [MapCalls](MapCalls.tel)
isolates the effect with eight independent loops of 100,000 increments.
The output distinguishes all eight lanes. Run it alongside the other
small benchmarks using `parallel.py`.

To compare the self-build, use a native compiler built from this tree.
The [wrapper](self-build.sh) records the CLI's input once, runs the
compiler with identical limits at one and four workers and checks the
entire replies with `cmp`. It returns the checked reply to the CLI.

```sh
work=$(mktemp -d)
telomare compile self-host/BuildMain.tel -o "$work/compiler" +RTS -A64m -M14G -K1G
COMPILER="$work/compiler" telomare compile self-host/BuildMain.tel \
  --compiler bench/native/self-build.sh --compiler-cells 240000000 \
  --emit obj --name nl_main -o "$work/BuildMain.o" +RTS -A128m -M4G -K1G
```

Numbering functions before scheduling let us compare different grouping
policies on an identical request. Consecutive functions rarely had
similar costs. Grouping by expression leaf count improved overlap, but
the largest four together exhausted even a fresh arena. Raising the
collection threshold globally also failed on large groups. The first
offer now probes the heads, so a group can run locally or start after an
early collection. A trial estimate of 64 cells per ordinary input pair
also suppressed a group that allocated 154 million cells for 3.84 million
input pairs. At 48 the group ran in parallel with room to spare. This
ratio is workload dependent and the recovery path is still necessary.

On this x86-64 host, the median of three runs per worker count on the
same four logical CPUs fell from **33.186 s to 30.430 s** (8.3% less
wall time). These are standalone compiler times, including input and
output and excluding CLI decoding and linking. Other checks were running
on the host. The six replies matched byte for byte. All runs used
630,390,161 logical debits. The four-worker runs reclaimed space eight
times and transferred about 128 million debits through map joins without
a serial finish or retry. Some of that work ran while the caller waited.
The largest group still ran locally, and four workers used more total CPU
time. The balanced MapCalls stream had warmed medians of 0.688, 0.515 and
0.203 ms at one, two and four workers respectively.

### Choosing frame slots

The compiler used to build a balanced tree of occupied physical slots
at every local binding. A trial that scanned the list of live slots
for each candidate removed the tree, but on a packed frame it searched
the same list once per occupied slot. To expose that case we generated
a step with 512 bindings of the form `xi = n + (i+1)` and returned all
512 values in a tuple. Compiling it took 48.3 million debits with the
tree and 78.9 million with the repeated scan.

The [new layout](../../self-host/X86.tel) bypasses lookups for
fixed header slots, recognizes a packed frame by its highest slot and
live count, and narrows the range containing the first gap by halves.
It took 42.4 million debits on the same wide program. All three
compilers emitted identical objects at widths 32, 64, 128, 256 and 512.
We also tried saving only mappings that changed a slot's index. This
required more tree insertions. On the four largest bodies of the
`4c834bd` self-build request, that trial allocated 371 million cells
versus 323 million when preserving the shape of the live map.

We compared the compiler at `4c834bd` with the revised compiler on the
same request to compile the revised BuildMain sources. The protocol and
240-million-cell arena match the self-build comparison above. Each row
shows median wall time over three runs per version on the same CPU set.
The two rows ran concurrently on disjoint CPU sets alongside other
checks, so compare versions within each row.

| Workers | Previous | Revised | Time saved |
| ---: | ---: | ---: | ---: |
| 1 | 33.789 s | 29.394 s | 13.0% |
| 4 | 31.176 s | 26.967 s | 13.5% |

Both versions produced byte-identical replies. Compiler debits fell
from 631,010,912 to 581,786,871. On four workers cumulative allocation
fell from 1.449 billion to 1.221 billion cells and collections from
eight to six. Neither version needed a retry or serial finish.

### Sharing the verifier's symbolic walk

With the frame changes above, the two specializations of
[`Verify.walk`](../../self-host/Verify.tel) occupied 3,791,325 and
3,749,504 bytes of native code. The callbacks differed only in the
evidence they recorded at a recursive call. Carrying that choice in
the accumulator gave us one 3,794,259-byte walk. Total instruction
bytes fell from 26,282,853 to 22,541,629 (14.2%).

We also tried a common list of strict and weak comparisons for both
proofs. It gave nearly the same code size but required an extra pass
to extract the strict comparisons for ordinary descent. A tagged
accumulator with separate list types avoids the pass. Both designs
reproduced the previous compiler's reply on its self-build input.

The saving comes from compiling a smaller program. We cross-checked
both versions on both inputs. For each input the two compilers gave
byte-identical replies and used the same number of logical debits.
Compiling the revised sources took 504,359,663 debits, down from
581,786,871. On four workers cumulative allocation fell from 1.221
billion to 1.062 billion cells and collections from six to five.

Each compiler built its own sources in the timing runs. The baseline
includes the frame changes above. We used the same arena, CPU sets
and concurrent test setup as the frame comparison, alternating which
compiler ran first in each of three pairs. Times are medians.

| Workers | Two walks | Shared walk | Time saved |
| ---: | ---: | ---: | ---: |
| 1 | 29.141 s | 24.963 s | 14.3% |
| 4 | 27.223 s | 22.690 s | 16.7% |

### Where automatic sharing could help

We examined the reachable native plan for the 860-function BuildMain
above. Grouping identical routines found 25 groups containing 64
routines. Keeping one copy per group would save just 48,973 instruction
bytes. Most of the duplication was inside different routines.

One tempting change is to stop inlining selected functions in
[`Calls.saturated`](../../self-host/Calls.tel). Forcing
`Symbolic.measure` and `Linear.impliesRow` through the existing instance
mechanism reduced the self-build output to 20,671,893 bytes. But that
boundary can hide facts from the verifier. Forcing the call to
`measure` in this smaller example changed acceptance to diagnostic 93.
Both branches return a positive divisor.

```haskell
measure n d = if d > 0 then d else n+1
step ((n,d),_) = (0,n / measure n d)
```

We tried extracting helpers **after verification** in a temporary
experiment. A Telomare tool serialized the reachable
[`NativePlan`](../../self-host/MachineCode.tel). An offline Python
pass grouped identical `LetSlot` and `Test` expressions, including
literal values, slot indices and callee identities in the comparison.
It considered larger expressions first and counted each extracted
body once when looking for smaller repetitions. Candidates had to
depend only on explicit slots, with no scheduler operations. The pass
renumbered free slots as arguments of a new framed function and left
local bindings in place. The ordinary Telomare x86 emitter compiled
the resulting plan. A round trip without extraction reproduced the
entire original native reply byte for byte.

Each resulting compiler then compiled the **same** BuildMain request
without the experimental pass. All replies matched the original.
The last column measures the runtime cost of the extra calls in the
compiler. These measurements exclude the cost of discovering and
rewriting duplicates.

| Minimum expression nodes | Maximum inputs | Helpers | Instruction bytes | Compiler debits |
| ---: | ---: | ---: | ---: | ---: |
| No extraction | | 0 | 22,541,629 | 504,359,663 |
| 512 | 4 | 45 | 19,683,067 | 523,138,456 |
| 128 | 4 | 228 | 17,818,931 | 525,655,334 |
| 128 | 2 | 187 | 18,794,311 | 508,042,835 |

With the 512-node cutoff, two four-input helpers accounted for
17,872,818 of the 18,778,793 extra entries. Each appeared in six
specializations of `Map.insertMapWith` and twice in `Map.deleteMap`.
Counting static uses alone would favor both of these hot expressions.
That led us to try a two-input cap. It cut native code by 16.6%
while increasing compiler debits by 0.73%. Reading the serialized plan
and emitting the native reply took 217.6 million debits with this cap
versus 274.7 million without extraction. Part of that saving comes
from decoding a smaller input, a step absent in the real compiler.

### Integrated native sharing

The [Telomare pass](../../self-host/Sharing.tel) keeps the two-input
cap and searches at decisions. The offline experiment considered
every suffix of a binding sequence. Searching only decisions retained
about 62% of the removable nodes in that experiment, with around
5,700 candidates instead of 147,000. For the integrated search we
count bindings and decisions, since operands require no separate
index. We also tried indexing the first binding in each arm. With the
same comparison budget on the original 860-function request, that
trial took 494.2 million debits versus 482.9 million for decisions
alone. Extra candidates competed for the same size buckets.

We then built the revised BuildMain sources with the previous
compiler and with a stable self-build of the new compiler. Both read
the same serialized request. These figures include discovery, full
comparisons, rewriting and the depth check.

| Metric | Previous | Sharing | Reduction |
| --- | ---: | ---: | ---: |
| Instruction bytes | 22,866,443 | 21,136,162 | 7.6% |
| Compiler debits | 509,945,426 | 489,956,865 | 3.9% |
| Cumulative cells on four workers | 1.074 billion | 1.032 billion | 3.9% |

The pass added 15 reachable helpers. To isolate their execution cost,
we ran the new compiler built by the previous compiler on the same
request. It spent 488,560,432 debits, so the extra calls cost 0.29%
in this workload. It emitted the same reply as the stable self-build.

The table shows median wall times over three pairs per worker count
using the same 240-million-cell arena. The first compiler alternated
between pairs. The one- and four-worker comparisons ran concurrently
on disjoint CPU sets alongside other checks. The gains are small
relative to timing variation. Each compiler returned identical bytes
across repetitions and worker counts.

| Workers | Previous | Sharing | Time saved |
| ---: | ---: | ---: | ---: |
| 1 | 26.499 s | 25.859 s | 2.4% |
| 4 | 24.914 s | 24.037 s | 3.5% |

### Sharing across caller slots

The optimizer compares repeated decisions up to a bijection of their
free slots. The two occurrences can read different parameters, but
they must agree on which reads repeat. The predicate and operands still
count towards the two-input limit.

I compiled the same BuildMain source bundle with two native compilers
built by the same parent. They differed only in Sharing.tel. The control
used the version from `1b2ef44`. The host used 260 million compiler
cells. Each timing covers a single compile and link on a busy machine.

| Slot comparison | Instruction bytes | Functions | Elapsed |
| --- | ---: | ---: | ---: |
| Identical indices | 35,178,626 | 1,036 | 47.69 s |
| Consistent renaming | 34,861,179 | 1,041 | 47.38 s |

The five additional helpers saved 317,447 bytes (0.90%). The elapsed
times give little evidence about speed. The code size reduction and
the [divisor counterexample](#where-automatic-sharing-could-help)
favor making this choice after verification. A large helper remains
visible during proof, even if its callers later share the same code.

## Instruction prediction

How much work does it take to predict a step's instruction count?
Run each executable on a single record and read `debits=` on stderr.
Compare the step's debits with the first field printed by `native-cost`
and the number printed by `native-time`. All three agreed in these runs.

| Step | Input | Step debits | Debits spent by native-cost | Debits spent by native-time |
| --- | ---: | ---: | ---: | ---: |
| Mix | 1,000 | 1,003 | 17 | 1 |
| Fib | 24 | 300,099 | 43 | 26 |
| Fib | 28 | 2,056,915 | 47 | 30 |

```sh
work=$(mktemp -d)
for step in Mix Fib; do
  for mode in exe native-cost native-time; do
    telomare compile "bench/native/$step.tel" --emit "$mode" -o "$work/$step-$mode"
  done
done
measure_step() {
  for mode in exe native-cost native-time; do
    printf '%s %s %s\n' "$1" "$2" "$mode"
    echo "$2" | "$work/$1-$mode" --state 42 --parallel-stats \
      --instructions 1000000000 --cells 2000000
  done
}
measure_step Mix 1000
measure_step Fib 24
measure_step Fib 28
```

These counts measure the native meter. The [instruction predictor](../../docs/execution.md#predicting-instruction-debits)
uses a closed formula for Mix. Both predictors use a rolling pair of
visit counts for Fib. As the counts grow, arithmetic can take longer
per debit.

At `f7e9329`, predicting both time and space for Mix took 52,121
debits for 1,000 updates and 520,121 for 10,000. The [range check](../../proofs/native-recursion.md#bounded-arithmetic-loops)
reduces both to 17 debits with state 42. Try a larger count using
only the forecast executable.

```sh
echo 1000000000000 | "$work/Mix-native-cost" --state 42 --jobs 1 \
  --parallel-stats --instructions 100
echo 10 | "$work/Mix-native-cost" --state 9223372036854775807 --jobs 1
```

The first run also takes 17 debits and prints `(1000000000003, 6, 3)`.
The second run falls back to the recurrence and prints `(13, 10, 7)`.
The first product and sum each need two limbs despite the small modulus.

### Serial peak space

At `7b10080`, predicting cells for Fib 24 and 28 took 20,931,803 and
143,469,719 debits. The reserve included every push in the call tree.
The [serial bound](../../proofs/native-recursion.md#serial-peak-space)
counts only pending suspensions, which now live on a
[separate stack](#a-separate-continuation-stack). With state 42, each
level adds two words. The reserve is five cells and the fresh bound two for
every input. The last two columns give the forecast when frames were cells.

| Input | Predicted stack words | Smallest successful `--stack` | Old reserve | Old fresh cells |
| ---: | ---: | ---: | ---: | ---: |
| 6 | 10 | 10 | 15 | 50 |
| 12 | 22 | 22 | 27 | 930 |
| 18 | 34 | 34 | 39 | 16,722 |
| 24 | 46 | 46 | 51 | 300,098 |
| 28 | 54 | 54 | 59 | 2,056,914 |

```sh
for n in 6 12 18 24 28; do
  echo "$n" | "$work/Fib-native-cost" --jobs 1 --state 42 --instructions 64
  for words in $(seq 1 64); do
    if echo "$n" | "$work/Fib-exe" --jobs 1 --state 42 --cells 5 --stack "$words" \
         --instructions 3000000 >/dev/null 2>&1; then
      echo "input $n fits in $words words"
      break
    fi
  done
done
```

The following historical measurements include two cells per frame
before the separate stack. Predictor timings and debits also predate
the runtime helper for inherited storage unless indicated otherwise.
The step's instruction charge is independent of that helper.

### Composing cell bounds

Use the same commands with `--state 42 --jobs 1`. For the first four
rows bind `n = readNat 0 i` and change the output of [Fib](Fib.tel).
The last rows use [FibBatches](FibBatches.tel) unchanged. The last
column measures the predictor's own instruction debits.

| Output or step | Input | Serial reserve | Smallest arena | Fresh bound | Predictor debits |
| --- | ---: | ---: | ---: | ---: | ---: |
| `fib n` | 18 | 39 | 34 | 16,722 | 37 |
| `1 + fib n` | 18 | 39 | 34 | 16,722 | 40 |
| `let k = fib n in (k,k)` | 18 | 40 | 34 | 16,723 | 39 |
| `fib n + fib (n+1)` | 18 | 42 | 36 | 43,779 | 67 |
| FibBatches | 1 | 41 | 34 | 33,444 | 41 |
| FibBatches | 10 | 41 | 34 | 334,422 | 41 |
| FibBatches | 48 | 41 | 34 | 1,605,218 | 41 |

At `589a32b`, the first row took 36 predictor debits. Computing the
actual result alongside visits and combining reports now adds one debit
there. The second and fourth rows used to take 1,166,335 and 3,053,550
debits. Computing a batch summary once also reduces prediction for ten
batches from 23,325,871 debits to 41. [Serial composition](../../proofs/native-recursion.md#composing-serial-calls)
keeps the temporary allowance independent of the number of batches
while the accumulator is immediate.

### Conditional and structural cell forecasts

Run `--emit native-cost` with `--state 42 --jobs 1 --parallel-stats`.
For the first row use [Fib](Fib.tel) with the following step.

```haskell
step (_, (s,i)) = let n = readNat 0 i in (s, if n < 2 then 0 else fib n)
```

The two debit columns measure the predictor itself. The reserve
columns bound live cells in the step.

| Step | Input | Debits at `5768d48` | Debits now | Old reserve | New reserve |
| --- | ---: | ---: | ---: | ---: | ---: |
| Conditional Fib | 18 | 1,166,336 | 39 | 16,725 | 39 |
| [Length](../../examples/surface/Length.tel) | 1,000 | 104,095 | 17 | 5 | 5 |
| [TailLength](TailLength.tel) | 1,000 | 35,087 | 17 | 5 | 5 |
| [SelectedTree](SelectedTree.tel) | 1,000 | 288,095 | 21 | 2,004 | 5 |

The historical tree columns used Tree before size reuse. The newer
columns used SelectedTree before conditional size propagation.
The conditional and direct Fibonacci steps both fit in 34 cells.
The [tree rule](../../proofs/native-recursion.md#space-for-structural-counts)
uses three stack words on this numeral input. It predicts five live
cells and two fresh cells with either one or four workers.
The [tree shape measurements](#predicting-tree-shapes) below cover
ordinary trees. The meter omits time spent scanning a spine or counting
nodes inside a runtime helper.

### Composing calls

To isolate the cost of predicting expressions around a recursive call,
keep the definition of `fib` in [Fib.tel](Fib.tel) and replace the step
with `step (_, (s,i)) = let n = readNat 0 i in (s, EXPR)`. Compile each
row with `--emit exe` and `--emit native-time`, then run both with input
`12`, `--parallel-stats` and the default initial state of zero.

| Expression | Step debits | Predictor at `e211ec3` | Predictor with composition |
| --- | ---: | ---: | ---: |
| `fib n` | 931 | 14 | 14 |
| `1 + fib n` | 931 | 64,834 | 14 |
| `fib n + fib (n+1)` | 2,437 | 169,797 | 28 |

Both predictors printed the exact step debit in every case. At `e211ec3`
only a final output call could use the equation. The new predictor
computes the cost of each call and drops the output addition. The two
calls in the last row use the same generated routine with different
arguments. They share the step entry debit.

### Structural recursion

For a list of 1,000 ones the right spine has 1,000 links. Each head
adds another pair, giving 2,000 pairs in all. Both versions of the
predictor printed the exact step debit on each row.

| Step | Step debits | Predictor at `0784adc` | Predictor with structural equations |
| --- | ---: | ---: | ---: |
| SumList | 1,003 | 41,019 | 1 |
| TailLength | 1,003 | 34,019 | 1 |
| Length | 2,003 | 103,033 | 1 |
| Tree | 8,003 | 567,031 | 1 |

```sh
work=$(mktemp -d)
awk 'BEGIN { printf "[1"; for (i=1; i<1000; i++) printf ",1"; print "]" }' > "$work/ones"
for src in examples/surface/SumList.tel bench/native/TailLength.tel \
           examples/surface/Length.tel bench/native/Tree.tel; do
  for mode in exe native-time; do
    echo "$src $mode"
    telomare compile "$src" --emit "$mode" -o "$work/run"
    "$work/run" --parallel-stats --instructions 100000000 --cells 2000000 < "$work/ones"
  done
done
```

The Tree row records the earlier forecast optimization. Both the step
and predictor now use the input size supplied by the host and cost one debit.
The three list predictors can still scan the right spine inside an
arithmetic primitive. One meter debit therefore gives no constant
wall-time guarantee. See the [derivation](../../proofs/native-recursion.md#structural-recursion).

### Nested calls

Running [FibBatches](FibBatches.tel) with zero, one, two and ten batches
tests whether prediction work grows with the outer loop. The two calls
to `fib 18` use one cost calculation for the entire record. At zero
batches the predictor skips that calculation. [MapCalls](MapCalls.tel)
runs eight loops with the same trip count and different accumulators.
The accumulators can be ignored when computing the cost.

| Step | Input | Step debits | Predictor before nested equations | Predictor with nested equations |
| --- | ---: | ---: | ---: | ---: |
| FibBatches | 0 | 3 | 19 | 2 |
| FibBatches | 1 | 33,448 | 2,332,596 | 21 |
| FibBatches | 2 | 66,893 | 4,665,173 | 21 |
| FibBatches | 10 | 334,453 | 23,325,789 | 21 |
| MapCalls | 1,000 | 8,038 | 289,154 | 2 |

```sh
work=$(mktemp -d)
for step in FibBatches MapCalls; do
  for mode in exe native-time; do
    telomare compile "bench/native/$step.tel" --emit "$mode" -o "$work/run"
    echo "$step $mode"
    case "$step" in
      FibBatches) printf '0\n1\n2\n10\n' ;;
      MapCalls) printf '1000\n' ;;
    esac | "$work/run" --parallel-stats --instructions 100000000 --cells 2000000
  done
done
```

Compare each executable's `debits=` count with the number printed by
its predictor. The predictor's own `debits=` measures its work.
The [accounting argument](../../proofs/native-recursion.md#nested-calls)
also covers loops where the inner cost changes on each iteration.

### Predicting space inside a map

[MapFib](MapFib.tel) runs a full batch with four different Fibonacci
arguments. With state 42 and one worker, the following counts compare
`native-cost` at `620bc1c` with [nested summaries](../../proofs/native-recursion.md#summaries-inside-the-recurrence).
The step debits and cumulative fresh bounds agree across versions.

| Input | Step debits | Previous predictor debits | Predictor debits | Previous reserve | Reserve |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 18 | 158,417 | 11,048,672 | 519 | 158,421 | 65 |
| 24 | 2,842,593 | 198,269,948 | 543 | 2,842,597 | 77 |

```sh
work=$(mktemp -d)
for mode in exe native-cost; do
  telomare compile bench/native/MapFib.tel --emit "$mode" -o "$work/$mode"
  printf '18\n24\n' | "$work/$mode" --state 42 --jobs 1 --parallel-stats \
    --instructions 250000000 --cells 2000000
done
```

For a smaller example, replace the list with `[n]`. At input 18 the
predictor went from 1,166,396 to 165 debits and the reserve fell from
16,730 to 44 cells. Even a single element benefits because the map
callback uses the same summary as a direct call.

The fresh bound can grow when a summary counts links that happen to
compress. With the singleton list at input 2, the step allocates ten
cells. The summary allows eleven. The serial reserve falls from 13
to 12, while the four-worker reserve grows from 13 to 14.

### Predicting parallelism inside a map

With state 42 and four workers, the full trace at `25904b3` and the
[summarized trace](../../proofs/native-recursion.md#summarizing-a-complete-fork-tree)
give identical answers in all seven fields. The last two columns
measure the predictor's own instruction debits.

| Step | Input | Work | Span | Full trace | Summarized trace |
| --- | ---: | ---: | ---: | ---: | ---: |
| Fib | 18 | 16,723 | 37 | 2,095,896 | 198 |
| Fib | 24 | 300,099 | 49 | 37,615,737 | 204 |
| MapFib | 18 | 158,417 | 52 | 19,855,449 | 1,340 |
| MapFib | 24 | 2,842,593 | 64 | 356,304,737 | 1,364 |

```sh
work=$(mktemp -d)
for step in Fib MapFib; do
  telomare compile "bench/native/$step.tel" --emit native-span -o "$work/$step"
  printf '18\n24\n' | "$work/$step" --state 42 --jobs 4 --parallel-stats --instructions 2000
done
```

To reproduce the full trace, use the older compiler and replace
`--instructions 2000` with `--instructions 450000000 --cells 24000000`.
At input 24 the map exposes 710,646 forks. Four rolling windows handle
the recursive calls, leaving the map's own scheduling events in the
trace. Increasing the input by six adds six window advances per lane.
Wide sums can also require extra work to count their limbs.

### Predicting repeated batches

At `062a967`, [FibBatches](FibBatches.tel) still generated a pair of
summaries and scheduling events for each batch. The earlier full trace
took 41,918,943 predictor debits for ten batches. Reusing
[one iteration's schedule](../../proofs/native-recursion.md#repeating-a-closed-schedule)
gives the following predictor debits with state 42 and four workers.

| Batches | Previous predictor | Repeated schedule |
| ---: | ---: | ---: |
| 0 | 166 | 165 |
| 1 | 525 | 524 |
| 2 | 858 | 603 |
| 10 | 3,522 | 603 |
| 48 | 16,176 | 603 |
| 1,000 | 333,192 | 603 |
| 1,000,000,000,000 | unmeasured | 603 |

```sh
work=$(mktemp -d)
telomare compile bench/native/FibBatches.tel --emit native-span -o "$work/span"
printf '0\n1\n2\n10\n48\n1000\n1000000000000\n' |
  "$work/span" --state 42 --jobs 4 --parallel-stats --instructions 1000
```

All seven fields agree for the six inputs tested on both versions.
To check those rows with the previous compiler, omit the last input
and raise the limit to 500,000. Checking the two inherited numerals inline
saves two debits per record, including those with zero or one batch.
For the larger inputs shown here the accumulator stays below `2^63`,
so the first batch also supplies the allocation cost for every trip.
Each batch contributes 8,361 forks. A trillion batches still have
maximum fork depth 18.

With input `9223372036854775807` and an instruction limit of 1,500,
the predictor uses 1,314 debits. The accumulator now crosses both
`2^63` and `2^64`. The predictor takes extra samples around those
crossings to price the two additions in each batch.

### Predicting tree shapes

[SelectedTree](SelectedTree.tel) counts the checkpoint on a zero command
and the input otherwise. It now selects the host size in one debit.
Use [Subtree](Subtree.tel) for the traversal measurements. Its
two-node command depends on an unknown projection.
The historical columns used the original Tree traversal. With state 42,
the first two inputs below both cost 4,095 step debits and expose
1,023 forks. The [shape summary](../../proofs/native-recursion.md#tree-height-and-live-frames)
counts a numeric subtree as a right chain of known height. Ordinary
pairs add one level to each child's path.

| Input | Depth | Span | Span predictor debits at `b8341af` | Span predictor debits now | Old serial reserve | Serial reserve now |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Balanced, 1,023 nodes | 10 | 23 | 519,348 | 2,224 | 2,562 | 516 |
| Numeral 1,023 | 1,023 | 2,049 | 521,918 | 180 | 7 | 5 |
| Numeral 1 trillion | 1 trillion | 2,000,000,000,003 | unmeasured | 180 | 7 | 5 |

Use four workers for `native-span` and one for the `native-cost`
reserve. The predictor's own debit count appears in `--parallel-stats`.

```sh
work=$(mktemp -d)
awk 'BEGIN { x = "0"; for (i=0; i<10; i++) x = "(" x "," x ")"; print x }' > "$work/trees"
printf '1023\n1000000000000\n' >> "$work/trees"
telomare compile bench/native/Subtree.tel --emit native-span -o "$work/span"
telomare compile bench/native/Subtree.tel --emit native-cost -o "$work/cost"
"$work/span" --state 42 --jobs 4 --parallel-stats --instructions 3000 < "$work/trees"
"$work/cost" --state 42 --jobs 1 --parallel-stats --instructions 3000 < "$work/trees"
```

The balanced tree takes 2,065 debits to predict with native-cost.
The step runs with the predicted 516 cells and 19 stack words.
A numeral of either size takes five cells and three stack words.
All three steps allocate two fresh cells. The continuation stack
has its own limit, so its frames no longer contribute to that count.

### Predicting counter loops

[MapCalls](MapCalls.tel) applies `spin n` to eight seeds in two
batches. Each lane returns its seed plus `n` in `n+2` debits.
With state 42 and four workers, the forecasts give `8*n+38` work,
`2*n+20` span, six forks and depth three. The table measures the
predictors' own instruction debits.

| Trips per lane | Cost at `148f368` | Cost now | Span at `148f368` | Span now |
| ---: | ---: | ---: | ---: | ---: |
| 0 | 1,323 | 1,057 | 2,344 | 2,208 |
| 1 | 1,603 | 1,049 | 2,624 | 2,200 |
| 1,000 | 289,315 | 1,049 | 290,336 | 2,200 |
| 1 trillion | unmeasured | 1,049 | unmeasured | 2,200 |

```sh
work=$(mktemp -d)
for mode in native-cost native-span; do
  telomare compile bench/native/MapCalls.tel --emit "$mode" -o "$work/$mode"
  printf '0\n1\n1000\n1000000000000\n' |
    "$work/$mode" --state 42 --jobs 4 --parallel-stats --instructions 3000
done
```

The [counter summary](../../proofs/native-recursion.md#constant-increments)
replaces the loop inside each callback. Both predictors still visit
all eight lanes. At zero the argument tuples compress further and
the fresh charge falls from 59 to 51 cells. All the additions in
these runs stay immediate. With wider results the summary visits
one threshold per limb.

### Predicting list lengths

A run of `bench/native/run.sh` with the third rebuilt compiler measured
2,281 ns for Length and 2,426 ns for TailLength on 1,000 links.
Both took 1,003 debits, two fresh cells and no continuation words.
Other tests ran concurrently. The two dispatch times varied in order
across the controls, so the reliable comparison is the identical
resource count. The table below predates accumulator conversion.

[Length](../../examples/surface/Length.tel) adds one as each recursive
call returns. [TailLength](TailLength.tel) adds one before each transfer.
Both use the [same count summary](../../proofs/native-recursion.md#constant-increments)
as MapCalls. With state 42 and four workers, the following table
measures the predictors' own instruction debits.

| Step | Input | Step debits | Span at `05a690c` | Span now | Cost now |
| --- | --- | ---: | ---: | ---: | ---: |
| Length | Numeral 1,000 | 2,003 | 104,157 | 126 | 17 |
| Length | List of 1,000 ones | 2,003 | 105,157 | 2,126 | 2,017 |
| Length | Numeral 1 trillion | 2,000,000,000,003 | unmeasured | 126 | 17 |
| TailLength | Numeral 1,000 | 1,003 | 35,149 | 132 | 17 |
| TailLength | List of 1,000 ones | 1,003 | 36,149 | 2,132 | 2,017 |
| TailLength | Numeral 1 trillion | 1,000,000,000,003 | unmeasured | 132 | 17 |

```sh
work=$(mktemp -d)
printf '1000\n' > "$work/lists"
awk 'BEGIN { printf "[1"; for (i=1; i<1000; i++) printf ",1"; print "]" }' >> "$work/lists"
printf '1000000000000\n' >> "$work/lists"
for src in examples/surface/Length.tel bench/native/TailLength.tel; do
  for mode in native-span native-cost; do
    telomare compile "$src" --emit "$mode" -o "$work/run"
    "$work/run" --state 42 --jobs 4 --parallel-stats --instructions 3000 < "$work/lists"
  done
done
```

The two inputs of length 1,000 each cost two fresh cells in either
step. The ordinary list occupies 1,000 additional inherited cells.
Measuring the input still visits those cells, and the runtime
arithmetic helper scans the ordinary part of the spine. For a numeral,
the entire spine length is already available.

### Predicting list sums

[SumList](../../examples/surface/SumList.tel) adds each head to its
accumulator. The [sum summary](../../proofs/native-recursion.md#summing-list-heads)
visits each ordinary link once and handles a numeric suffix as a
single run of zeros. These are the predictors' own instruction debits
with state 42 and four workers.

| Input | Step debits | Cost at `40cb6de` | Cost now | Span at `40cb6de` | Span now |
| --- | ---: | ---: | ---: | ---: | ---: |
| Numeral 1,000 | 1,003 | 42,085 | 19 | 42,149 | 134 |
| `(7,1000)` | 1,004 | 42,128 | 22 | 42,192 | 137 |
| List of 1,000 ones | 1,003 | 43,085 | 3,019 | 43,149 | 3,134 |
| Numeral 1 trillion | 1,000,000,000,003 | unmeasured | 19 | unmeasured | 134 |

```sh
work=$(mktemp -d)
printf '1000\n(7,1000)\n' > "$work/lists"
awk 'BEGIN { printf "[1"; for (i=1; i<1000; i++) printf ",1"; print "]" }' >> "$work/lists"
printf '1000000000000\n' >> "$work/lists"
for mode in native-cost native-span; do
  telomare compile examples/surface/SumList.tel --emit "$mode" -o "$work/run"
  "$work/run" --state 42 --jobs 4 --parallel-stats --instructions 3500 < "$work/lists"
done
```

In these runs, counting inherited cells cost two extra visits
per ordinary link. The sum itself adds one visit per link. For a
wide accumulator the predictor also measures each new sum's width.
Adding zero still incurs the ordinary forecast's limb charge, even
when the step reuses the value. With input `(9223372036854775808,1000000000000)`
and one worker, `native-cost` reports a reserve of ten cells and a
cumulative bound of 1,000,000,000,003.

### Predicting right folds

These two versions of a list sum [add on return](../../proofs/native-recursion.md#summing-on-return).
The explicit recursion has a literal base. The Prelude version passes
the seed through every call. Both steps cost `3 + 2*length` debits.
The table measures the predictors' own debits with state 42 and four
workers.

| Form | Input | Cost at `8a5ed81` | Cost now | Span at `8a5ed81` | Span now |
| --- | --- | ---: | ---: | ---: | ---: |
| Explicit | Numeral 1,000 | 147,091 | 20 | 147,155 | 129 |
| Explicit | List of 1,000 ones | 144,091 | 4,020 | 144,155 | 4,129 |
| Explicit | Numeral 1 trillion | unmeasured | 20 | unmeasured | 129 |
| `foldr` | Numeral 1,000 | 180,099 | 20 | 180,163 | 134 |
| `foldr` | List of 1,000 ones | 177,099 | 4,020 | 177,163 | 4,134 |
| `foldr` | Numeral 1 trillion | unmeasured | 20 | unmeasured | 134 |

```sh
work=$(mktemp -d)
cat > "$work/Direct.tel" <<'TEL'
total [] = emptyTree
total (x:xs) = extendTree (total xs) x
step (_, (s,i)) = (s,total (forest i))
TEL
echo 'step (_, (s,i)) = (s,foldr (flip extendTree) emptyTree (forest i))' > "$work/FoldSum.tel"
printf '1000\n' > "$work/lists"
awk 'BEGIN { printf "[1"; for (i=1; i<1000; i++) printf ",1"; print "]" }' >> "$work/lists"
printf '1000000000000\n(7,1000000000000)\n' >> "$work/lists"
for src in "$work/Direct.tel" "$work/FoldSum.tel"; do
  for mode in native-cost native-span; do
    telomare compile "$src" --emit "$mode" -o "$work/run"
    "$work/run" --state 42 --jobs 4 --parallel-stats --instructions 4500 < "$work/lists"
  done
done
```

Each ordinary link cost one visit to save the head and one to
consume it, plus the two visits for inherited storage. On the last
input, `foldr` takes 24 cost predictor debits and 138 span predictor
debits. When frames were cells, saving seven first made all trillion
subsequent frames ordinary, and the step needed a trillion cells. Now the
trillion zero heads share one stack word.

## Does regrouping a lawful fold help?

Run `python3 bench/native/regroup.py` from the repository root. Set
`TELOMARE` to use an existing CLI. The script compiles five source
variants, checks the output against an independent left-to-right
calculation and compares both native debit forecasts to the step meter.
It times warm streams with 15 measured records after three warmups,
rotating the order. Stats come from separate single-record runs.

[Regroup.tel](Regroup.tel) uses a user-defined monoid of affine functions.
At base 10 with zero loop iterations, the second field spells 12345678.
Reversing the halves would give 56781234. The compiler proves a generic
law for four arbitrary elements followed by an arbitrary suffix result
`z`. Swapping the arguments to the outer `combine` on the right of
`split` fails that proof. The law covers the regrouping of values, leaving
callback evaluation, list traversal and resource accounting to the compiler.

* Direct uses `foldMapWith listOps` to keep the original right fold.
  It can already run the recursive call and the current element's loop
  independently.
* Automatic uses `mapFold`. The benchmark checks that both forecasts
  match Split and differ from Direct.
* Mapped materializes all eight results using the existing batched map,
  then folds them in order.
* Prefix maps four elements and uses the right half's result as the
  initial value for a right fold over those four. This preserves all
  parentheses and requires no associativity.
* Split reduces two four-element lists independently, then combines
  their summaries in order. Only this change needs the law.

The list is a literal. Splitting costs no traversal here. On a dynamic
linked list, finding a midpoint and copying a prefix could erase a win.

### Local x86-64 measurements

These measurements predate the separate continuation stack and include
frames in the fresh cell counts. Each callback ran 100,000 iterations at base 10. Times are milliseconds
per record, taking the median of nine runs of the comparison loop on
the same executables. The first two timing columns compare the previous
half split with the current reservation policy at four workers and two
million credits. The last two use the new policy. A compiler rebuild and
tests were running concurrently.

| Schedule | Old 4 workers, 2M | 4 workers, 2M | 4 workers, 16M | 1 worker, 2M | Fork depth | Fresh cells |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Direct | 1.934 | 0.920 | 1.074 | 1.484 | 8 | 70 |
| Automatic | 0.780 | 0.573 | 0.687 | 1.167 | 5 | 76 |
| Mapped | 0.807 | 0.752 | 0.756 | 1.487 | 3 | 103 |
| Prefix | 0.611 | 0.632 | 0.597 | 1.450 | 5 | 91 |
| Split | 0.572 | 0.565 | 0.579 | 1.157 | 5 | 76 |

Direct and Split had nearly identical logical spans (100019 and
100011). The old [runtime](../../runtime/c/newlang_arena.c) lent each
offer half the remaining credits. Three outstanding offers left about
250,000 of two million credits for a suffix needing over 500,000.
Direct replayed the record in all seven samples at four workers. With
the new policy it replayed none of them. The final debit stayed 800035.
At that exact budget both versions still retried and the new policy
discarded more work before retrying (about 757,000 versus 400,000 debits).

Dividing every offer by the worker count fixed that 2M case but gave
a balanced pair of 400,000-iteration loops too little per child at
850,000 credits. All seven samples finished serially. The compiler
now distinguishes calls made alongside a continuing loop from ordinary
binary forks. Four-lane batches also share credits evenly. Mapped at
its exact 800056-debit budget went from seven retries to zero in seven
samples with four workers.

Using all free slots in the loop estimate starved short folds on large
pools. With 16 workers, Automatic fell back to serial execution in all
seven 2M samples. Limiting a chain to four offers and keeping four
shares for its caller avoided those fallbacks. The same policy avoided
replay on 32- and 128-element lists with 25,000 and 6,250 iterations
per element at 4, 8, 16, 32 and 64 workers. The cost is a ceiling on
how many workers a single descending traversal can occupy. Independent
branches can each start their own chain.

Timing varies with scheduling and machine load. Automatic ranged from
0.563 to 0.770 ms at 2M with four workers. Prefix was competitive while
preserving the original parentheses. The automatic split used fewer
fresh cells than Prefix in the forecast.

Even the allocation ranking depends on the input. With no loop work,
switching the base from 10 to ten billion changed Direct's forecast
from 70 to 129 fresh cells and Split's from 76 to 119. Regrouping
changes the widths of intermediate products. A rewrite must forecast
the chosen code afresh.

### What the compiler chooses

[Link.tel](../../self-host/Link.tel) gives the bundled Prelude's
`mapFold` its own three-argument closure for entry specialization.
This preserves the implementation through partial application.
[Calls.tel](../../self-host/Calls.tel) looks for the complete list
among the last 16 statements of the current block. For at least eight
known cells, it builds a prefix from the existing head values and
reuses the original suffix. Both calls use the original definition.
The final `combine` selects a method from the same implementation.
This gives one split, with the extra element on the right for odd
lengths. A shared input can keep the original prefix live as well.

The threshold is experimental. Cheap callbacks may just pay for an
extra identity and combine. Unknown tails, short lists and ordinary
`foldr` keep their old schedules. The compiler verifies the chosen
program before lowering. If certification fails, it retries with the
ordinary definition. The rule relies on the shipped definition of
`mapFold` and the Monoid laws. The compiler does not search user laws
or compare alternative forecasts at run time.

[Scanner.tel](../../self-host/Scanner.tel) already reads digits with
the same affine update. Most source numerals are short and the current
loop avoids computing powers of ten. It makes a useful negative control.
The more tempting [X86.tel](../../self-host/X86.tel) block builder
has a different obstacle. Joining fragments constructs a `Together`
tree. Two associations produce structurally different values. Equality
of the emitted bytes alone would leave the other consumers of that tree
unchecked.

## Keeping only the fold result

[OrderedTree.tel](OrderedTree.tel) scores a leaf as zero and a pair as
`1 + 2*left + right`. A two-link left chain scores 3 and a two-link
right chain scores 2. The result depends on both order and grouping.

```sh
work=$(mktemp -d)
telomare build bench/native/OrderedTree.tel -o "$work"
printf '[1,2]\n[2,2]\n[3,0]\n0\n' | "$work/OrderedTree.step"
python3 bench/native/stream_fold.py
```

The example prints 5, 13, 40 and 40. Send `[0,t]` to replace the
tree, `[1,t]` to attach `t` on the left, `[2,t]` to attach it on the
right, or `[3,0]` to pair the old tree with itself. The second field
of command 3 is ignored. Other inputs read the current score.

[StreamFold.tel](StreamFold.tel) runs the same polymorphic edit in
two ways. `replay 0 score change` constructs the next tree and folds it.
`maintain 0 score encode decode change` stores only its score. The edit
can inspect the command, but the signature of `change` keeps the old
value abstract. The user opts into this representation at the call site.
Ordinary specialization then produces the incremental update.

The compiler checks two laws that meet at `advance`, the update on a
folded value. The first holds for **any** leaf value and binary operation.
Let `F = reduceTree leaf node`. For every old tree `s` and raw input
`i`, including malformed commands, `simulation` states

```text
snd (replay leaf node change s i) = advance leaf node (F s) i
```

The [one-layer proof](../../docs/self-hosting.md#opening-a-verified-call)
uses `F(treeCons l r) = node (F l) (F r)`. Either child can be the old
tree, including both at once. The [nonempty test](../../docs/self-hosting.md#repeated-patterns)
keeps both evaluations of the command parser consistent.

For every score `n` and input `i`, `checkpoint` checks that running
`summary` from `encode n` returns `(encode next,next)`, where
`next = advance 0 score n i`. The codec laws cover initialization and
round trips. Together these laws let us apply the same argument at the
next record. They establish agreement between the two implementations.
The independent model below checks the intended meaning of the tags.
Rebuild the compiler to check the new laws. Earlier versions report
error 99.

**Checkpoint migration is one way.** Start at zero or fold the old
checkpoint once with `reduceTree 0 score` and encode that result.
Never pass a raw tree directly as a score. Recovering the original tree
requires an earlier raw checkpoint or the input history. An edit that
needs to inspect old children, such as deletion at a key, needs more
state. See the interval tree below.

The [driver](stream_fold.py) compares both programs with an independent
tree model on 116 commands and again after a restart. Predicted and
measured debits agreed throughout, totaling 1,302 for the summary and
16,432 for replay on the original stream. Starting at zero, 90 consecutive
duplications returned `(3^90-1)/2` at one debit per command. This still
requires wide arithmetic. Inserting a fresh tree costs a fold of that tree.

Local x86-64 medians for repeated `[1,2]` include startup, pipes and
commit. The driver alternates versions for one warmup and seven trials.

| Records | Summary (ms) | Replay (ms) |
| ---: | ---: | ---: |
| 128 | 1.73 | 4.54 |
| 512 | 2.22 | 50.89 |

An earlier version built and interpreted an explicit edit tree. A
duplication cost seven debits and a query cost three. Passing constructors
directly brought both to one. Supplying the leaf explicitly also removed
72 bytes of code for decoding zero. The resulting native step object
matched a hand-written update byte for byte with the same entry name.

### Keeping the raw checkpoint alongside the score

The same driver also builds `Cached` by replacing `summary s i` in
the step with `cached s i`. [StreamFold.retain](StreamFold.tel) runs
the polymorphic edit once on pairs of trees and scores. Injecting a
new tree folds it once. Joining two values builds one tree node and
combines the scores in child order. Duplicating the old value shares
the old tree and uses its score twice.

The `retained` law in [OrderedTree](OrderedTree.tel) checks both fields
against replay for an arbitrary leaf and node operation. The codec
laws check how the concrete step loads and stores those fields.
Starting with the fold of the original tree, each update therefore
preserves the invariant that the stored score is the fold of the
stored tree. Swapping just the raw children in `retain` fails this law.

Start at zero or pass `--state '[RAW]'`, substituting the original
checkpoint for `RAW`. The singleton tells the program to compute the
initial score. During execution it stores `[RAW,SCORE]`. Only use
this warm representation with a trusted score. The `snapshot`
projection returns the original raw checkpoint. The driver checks
all 116 snapshots against a separate tree model and restarts with
the third snapshot wrapped in a singleton. This protocol is opt-in.
The native host and its checkpoint format are unchanged.

| Implementation | Debits on 116 records | Can recover the raw tree |
| --- | ---: | --- |
| Replay | 16,432 | Yes |
| Cached | 1,304 | Yes |
| Summary | 1,302 | No |

The two extra debits initialize the empty tree's score. With a warm
cache, 90 successive duplications each use one debit. The step,
`native-time` and `native-cost` agree throughout. The earlier
predictor visited every logical occurrence to count inherited cells
and exhausted its default instruction budget on record 22. The
[runtime walk](../../runtime/c/newlang_arena.c) reuses the count for
each shared subtree. In a local run the last record took 482 predictor
debits for cost and 546 for span, excluding time inside helpers.
The default reserve still counts every occurrence. A raw snapshot can also
grow exponentially when printed.

With `--stream-reserve` the driver checks all 90 scores in an arena
of **115 cells**. The live-cell forecast matched the measurement host
on every record in this run.

| Charge carried into the next record | Maximum dispatch reserve |
| --- | ---: |
| Entire preceding dispatch | 1,296 |
| Possible sources of the successor plus work | 856 |
| Also count reachable ordinary pairs once | 115 |

A duplication keeps the new tree node and replaces the cache wrapper
and score. Charging previous wrappers and arithmetic temporaries
again accounts for much of the gap. The tighter limit also exposed
a separate host cost. Before the [size retry](../../proofs/native-recursion.md#retrying-the-successor-size)
released intermediate sums, the step exhausted 115 cells on record 77
while preparing the next state. At 512 records even keeping the last
child sum until after allocating the parent was too expensive. The
driver also checks all 1,024 scores in 1,164 cells, reusing the child
storage once the arithmetic banks hold the sum. A dispatch bound
alone still cannot guarantee that host processing will fit.

The compiler independently [simplifies folds over shared children](../../proofs/native-recursion.md#ordered-folds-over-shared-children)
within a step. It cannot infer the cache invariant across records.
For a stream that only needs the score, the smaller summary avoids
both retaining and forecasting the raw tree.

### Measuring the inherited reserve on a shared tree

This probe isolates the cost of counting inherited cells. Starting at
`[1]`, each record adds one pair whose children refer to the same tree.

```sh
work=$(mktemp -d)
echo 'step ((n,_),(s,i)) = (treeCons s s,n)' > "$work/Diamonds.tel"
telomare compile "$work/Diamonds.tel" --emit native-cost -o "$work/cost"
awk 'BEGIN { for (i=0; i<91; i++) print 0 }' |
  "$work/cost" --state '[1]' --instructions 200 --cells 192
```

After k duplications, the state has k+1 distinct ordinary cells,
`2^(k+1)-1` ordinary cell occurrences and `3*2^k-1` logical nodes.
The [native regression](../../self-host/BuildCheck.hs) checks both
forecasts against these formulas and restarts from an expanded copy.
The reserve adds three boundary cells, the limbs of the logical size
and two fresh cells to the occurrence count.

Run the same probe with `--stream-reserve` on the cost executable.
The [stream rule](../../proofs/native-recursion.md#carrying-a-reserve-across-records)
carries the old payload plus one new cell per duplication. The three
boundary wrappers, the size used only for output and the outer result
pair all disappear at commit. Record 91 reports 98 cells, matching
the measurement host. Carrying the whole preceding dispatch reserve
gave 509 cells. The default is `2^91 + 6`.

After four duplications the uninterrupted stream reports 10 cells
for the next step. Starting both executables from the expanded
checkpoint instead gives 36 cells, including all 31 ordinary state
cells. The default report also gives 36. The tighter report assumes
the step retains its actual state across records.

For the first 19 records the old and new cost forecasts printed
identical reports. The median time including process startup fell
from 29.81 to 1.01 ms on a local x86-64 machine, with one warmup and
nine alternating trials. Counting only predictor debits would miss
the work that now runs inside the helper.

## Incremental ordered folds across stream steps

[SegmentFold.tel](SegmentFold.tel) explores an opt-in persistent interval
tree in Telomare. [EditFold.tel](EditFold.tel) stores affine functions at
keys 0 through 1023 and applies them in increasing key order. Send
`[key,a,b]` to set a function `x -> a*x+b`, `[key]` to delete it, or
`0` to read the result. Out-of-range keys leave the state unchanged.

```sh
python3 bench/native/edit_fold.py
```

The driver builds both versions in a temporary directory. Set `TELOMARE`
to an existing CLI and optionally `COMPILER` to a native compiler.
For a short example, send these lines to the built EditFold.step program.

```text
[3,1,2]
[2,0,5]
[4,1,1]
[2]
```

The answers are `(1, 2)`, `8`, `9`, and `(1, 3)`. The host prints
`(0,b)` as the numeral `b+1`. The second edit resets the input to 5
before the addition at key 3. Deleting the reset restores the dependence
on the input. A single running aggregate loses information here.
For example, adding any constant at key 1 leaves the reset result
unchanged, yet that constant matters once the reset is deleted.

Both versions copy the edited path, share untouched siblings and prune
empty branches. `recompute` stores just the children at each branch and
folds the occupied tree after each command. `incremental` also stores
the left-to-right summary at each branch. An edit rebuilds at most one
summary per level and a query reads the root. The checked `regroup` law
justifies replacing an interval by its summary before any suffix.
It covers the algebraic step only. Callers must supply a round-tripping
codec and a valid checkpoint. Start with zero and replay edits if changing
the representation, width, monoid or codec. Loading a raw cached tree
trusts its summaries.

The driver checks both versions against direct evaluation at 0 and 1,
compares forecast and measured debits on 119 commands per version,
and checks commit at the exact instruction limit and rollback one debit
below it. Timings use 1,024 replacements per run, alternating versions
with one warmup and seven measured runs. Each run starts with the first
N keys populated. The [timing host](edit_fold.c) measures generated
dispatch inside the complete committing step, excluding line I/O.
These edits preserve the tree shape and use small coefficients. The
host checks after every edit that live cells equal the initial count.
Sample medians in microseconds per edit on x86-64 follow.

| N | Cached dispatch | Plain dispatch | Cached step | Plain step | Cached live cells | Plain live cells |
|---:|---:|---:|---:|---:|---:|---:|
| 1 | 2.14 | 2.78 | 2.74 | 3.28 | 32 | 12 |
| 16 | 1.93 | 4.33 | 2.70 | 4.94 | 95 | 53 |
| 256 | 1.97 | 42.35 | 3.04 | 45.84 | 1,283 | 769 |
| 1,024 | 1.93 | 158.98 | 3.10 | 171.36 | 5,117 | 3,071 |

At full occupancy the first edit costs 23 debits and 85 fresh cells
with summaries versus 4,117 debits and 7,208 fresh cells without.
The following query costs 1 versus 4,095 debits. Those measurements included
continuations in the arena. With separate stacks, the cached edit uses
20 stack words and 65 fresh cells. Recomputing uses 30 words and
2,073 fresh cells. The cached tree retains about 67% more cells after the stream.

### Where the host spends time

In a separate instrumented run on the full cached tree, a step took
47.73 µs before the [arena changes](../../runtime/c/newlang_arena.c).
Clearing the mark bytes with a single memset brought this to 42.28 µs.
Skipping the collection after counting a parsed input with an immediate
size brought it to 33.82 µs. Reusing immediate sizes of surviving pairs
brought it to 12.31 µs. The last change reduced candidate counting from
21.86 to 0.27 µs. The experiment timed input counting through staging
cleanup, candidate counting through mark cleanup, and commit separately
with a monotonic clock. These probes are omitted from the regular driver.

At that point tracing and sweeping at commit still took 9.58 µs.
A shared subtree contributes its logical size once per occurrence.
Deciding when its storage can be freed requires knowing which references
remain. The [incremental collector](../../docs/execution.md) tracks
those references on committed cells. In another instrumented run
commit took 0.63 µs on the full tree. The index for 5,117 cells used
40,940 bytes outside the arena. The plain fold creates enough garbage
to stay on the full collector.

Why start indexing at 256 live cells? In a sweep of smaller cached
trees, indexing increased host time at 135 cells from 0.79 to 1.06 µs
per edit. At 252 cells both approaches took about 1 µs. By 489 cells
indexing reduced host time from 1.54 to 1.15 µs. This crossover depends
on how many cells each edit allocates. The cutoff is a heuristic.

Simply postponing collection until three quarters of the arena was in
use changed which inputs the host accepted. In a 240-cell arena, store
a list of 160 ones, clear the state, then send the list again. The
second load failed with `InputTooLarge` because the parser needed
those dead cells before the next commit. Incremental reclamation passed
this case. [BuildCheck](../../self-host/BuildCheck.hs) also covers
repeatedly sharing a subtree, promoting one of its children back to the
root and rolling back after an output limit failure.

With bounded arithmetic and codecs, the fold updates logarithmically
many summaries. Incremental commit visits the fresh cells and released
cells. The full step can still clear marks across the arena, rebuild
the index or trigger a full collection.
