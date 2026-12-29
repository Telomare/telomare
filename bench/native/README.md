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
to count how often generated code calls the runtime's constructor, tail and
arithmetic entry points. Direct calls between generated functions don't
go through the runtime and are not counted.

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

These results predate [inline arithmetic](#inline-arithmetic), boundary size
reuse and the [register convention](#a-register-convention). So do the cell
counts in all other sections. Calls no longer build a list of arguments, so
current builds allocate fewer cells.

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
   longer than C using the same arithmetic helpers. A benchmark-only
   wrapper handled immediate addition, monus, multiplication
   and comparisons, falling back to the runtime on overflow or other
   operands. It kept the generated calls, debits and allocation counts.
   The emitter now does the same inline, so we removed the wrapper.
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

**Remaining cost.** A chain with nothing worth sharing still ran about
45% slower with several workers. Idle workers made every fork ask the
scheduler. The baseline had the same problem. The [debit
clock](#a-debit-clock) removes most of it.

## A debit clock

The scheduler used to offer work whenever a worker was idle, so the tasks
depended on timing. Now a task turns its oldest waiting fork into a new
task after every 4,000 debits of its own work. Debits depend only on the
program and its input, so every run with at least two workers creates the
same tasks. Each fork writes a record inline and calls the runtime only if
it became a task. The baseline is `7b6c7fe`.

These runs also used the Ryzen 7 7840HS, pinned to CPUs 0, 2, 4 and 6,
which are separate cores. Times are medians in milliseconds per record.

| Record | Baseline, 1 worker | 4 workers | Clock, 1 worker | 4 workers |
| --- | ---: | ---: | ---: | ---: |
| Fib, 28 | 4.40 | 1.81 | 5.00 | 1.74 |
| MapFib, 28 | 44.8 | 20.3 | 45.0 | 15.8 |
| MapCalls, 1,000,000 | 13.3 | 3.54 | 13.4 | 3.51 |
| Tree, numeral 1,000,000 | 9.25 | 13.7 | 9.61 | 11.3 |
| FibBatches, 400 | 30.8 | 14.6 | 29.5 | 22.8 |

FibBatches is slower than before with four workers. Its groups are short,
so few forks are old enough to become tasks before their join. A clock of
10,000 debits made it worse. Fib takes 13% longer with one worker, and we
have not explained that. MapFib and FibBatches run the same recursion
without the cost.

**Self-build.** With 1.4 billion cells, enough to avoid any collection,
the dispatch that compiles BuildMain took these times in seconds. Each is
the median of three runs.

| Scheduler | 1 worker | 4 workers | Speedup |
| --- | ---: | ---: | ---: |
| Baseline | 12.84 | 10.85 | 1.18x |
| Clock | 12.71 | 9.63 | 1.32x |
| Clock, regions of 8,192 cells | | 8.71 | 1.46x |

A simulation over the recorded forks predicted 1.47x with four workers
and 1.63x with any number. The last row changes how many cells a worker
reserves at once, from 128. We kept 128 at first because the parallel
forecasts charge for the unused cells. Clocks between 2,000 and 10,000
debits gave about the same time.

**No gain at the usual size.** With 260 million cells the same compile
took 19.6 to 20.7 s with four workers and 18.4 to 18.9 s with one, much
like the baseline. The caller could only collect once it had joined all
its tasks. Space ran out while some were outstanding, so it finished with
one worker. [Memory per task](#memory-per-task) fixes this.

**Checks.** We ran five programs 1,296 times on two, four and eight
workers with a clock of 300 debits, varying the arena and the instruction
limit. Two thirds of the runs used thread, address or undefined behavior
sanitizers. Every result and refusal matched one worker. Where neither
limit was tight, we also compared the task counts, and they were the same
on every run.

## Memory per task

Each task now owns the blocks of cells it fills and collects them while the
others keep running. Joining a task takes over its blocks. The
[memory argument](../../proofs/native-recursion.md#shared-arena) explains
why this needs neither a pause nor a write barrier. The baseline is
`5c26aa5`, on the same machine as above. The runs with eight workers could
use all 16 logical CPUs.

This is the dispatch that compiles BuildMain with the usual 260 million
cells, the median of three runs in alternating order. Both sides use the
same object, and all 18 replies were identical. Another program kept about
two CPUs busy throughout.

| Workers | Baseline | Memory per task | Peak memory before | After |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 17.49 s | 16.36 s | 5,106 MiB | 5,065 MiB |
| 4 | 19.10 s | 12.57 s | 5,145 MiB | 4,672 MiB |
| 8 | 18.95 s | 12.29 s | 5,144 MiB | 4,648 MiB |

Small records barely collect, so they mostly show the cost of allocating.
Each is the better of two medians, in milliseconds.

| Record | Baseline, 1 worker | 4 workers | Per task, 1 worker | 4 workers |
| --- | ---: | ---: | ---: | ---: |
| Fib, 28 | 5.17 | 1.81 | 4.60 | 1.67 |
| MapFib, 28 | 47.3 | 17.6 | 45.2 | 17.2 |
| MapCalls, 1,000,000 | 13.8 | 3.66 | 10.4 | 2.75 |
| Tree, numeral 1,000,000 | 9.85 | 10.7 | 10.6 | 11.0 |
| FibBatches, 400 | 30.0 | 23.7 | 31.9 | 24.8 |

**What helped.** Separate heaps alone brought four workers to 15.6 s.
Keeping free cells as runs instead of a linked list made it 14.2 s, because
allocation is a bump of a counter and a sweep only reads marks. Keeping
marks between collections made it 13.2 s, since live cells are usually
traced once. The rule below accounts for the rest. Blocks of 1,024 cells
were about 0.4 s slower than blocks of 8,192.

**When to collect.** A heap collects once it has as many unmarked cells as
the arena has unclaimed. Our earlier rules compared the size of the heap
with its live cells or kept part of the arena in reserve. Each needed a
constant, and each value either collected thousands of times or let some
task run out of space. The present rule collects 12 or 13 times.

**Running out of space.** At first a task that found no block failed, and
the caller finished alone. Idle heaps made that happen too often. A task
that waits at a join, or has finished and not been joined, kept garbage
that no other thread could collect. We ran a Fibonacci step whose sums each
take a cell 500 times per size. It needs only a few dozen live cells and
allocates 525,176. With eight workers 1% to 7% of the runs finished
serially, at every size from 50,000 to 300,000 cells.

Now such a task waits while all heaps are collected, the idle ones
included. None of 7,500 runs with 16,000 to 300,000 cells finished serially,
on two, four or eight workers. At 4,096 cells most runs with eight workers
still do.

This table shows the self-build dispatch before and after that change. All
times are medians of three runs in alternating order, in seconds, and all
60 replies were identical. They were taken when the machine was less busy
than for the table above. One worker takes about 16 s.

| Cells | 4 workers, failing | Waiting | 8 workers, failing | Waiting |
| ---: | ---: | ---: | ---: | ---: |
| 260 million | 12.4 | 11.9 | 11.6 | 11.7 |
| 200 million | 12.7 | 12.8 | | |
| 150 million | 17.7 | 17.1 | 20.6 | 16.6 |
| 120 million | 18.3 | 17.2 | 17.6 | 16.8 |
| 90 million | 21.5 | 21.4 | 20.1 | 20.8 |

Several workers hold more live cells at once than one does, so at 150
million cells and below the caller still finishes alone. That now costs
little more than starting with one worker.

**What we dropped.** An idle heap could also be collected in advance, once
its garbage times the number of workers reaches the space left. None of
3,000 runs fell back, but the self-build with four workers went from 12.7
to 16.2 s. Our first version of waiting resumed as soon as one block was
free. At 150 million cells it collected hundreds of times, fell back in the
end and took 28 s. Waiting for a sixteenth of the arena once took 90 s. An
eighth and a quarter gave about the same times. Waiting as soon as a
collection leaves less than an eighth made 180 million cells too few.

**Checks.** The 1,296 runs described above passed again, also with a
runtime that collects almost constantly and overwrites every free cell. We
compiled MapFib with that runtime at 20, 3 and 1.5 million cells on two,
four and eight workers, with thread, address and undefined behavior
sanitizers. The replies were identical, including runs that fell back.

For waiting we repeated the 1,296 runs and compiled MapFib again, down to a
million cells. We also ran the Fibonacci step 8,050 times at 100 to 20,000
cells on up to 16 workers, with a clock of 300 debits and every free cell
overwritten. In 1,050 of those runs a sanitizer was on. Every answer was
right and nothing hung. Counters in a separate build showed thousands of
waits that ended with space and thousands that gave up.

## Parallel compiler passes

With unlimited workers and no overhead, the clock's tasks could make the
self-build at most 1.65 times as fast. We measured that by running a modified
runtime that tracks the longest chain of dependent work through the actual
tasks. Of the 423 million debits on that chain, emission took 106 million,
modules and promises 96, verification 86, specialization 70, planning and
sharing 51, and parsing 11.

Most of these passes repeat independent work over a list. They were serial
only because each item received the previous one's error or summary. The
table gives work and the longest chain in millions of debits after each
change.

| Change | Work | Longest chain | Ratio |
| --- | ---: | ---: | ---: |
| Baseline, `5f52426` | 698 | 423 | 1.65 |
| Prove recursive groups independently | 669 | 387 | 1.73 |
| Fork every element of a map | 669 | 314 | 2.13 |
| Map over promises, plans and size summaries | 669 | 280 | 2.39 |
| Allocate frame slots with fewer passes | 663 | 277 | 2.40 |

**Verification.** Size summaries need no proofs, so they are now computed
first. The verifier then maps over the groups. This also saves work, since a
retry keeps the proof of every group it can't affect. In exchange, a program
with a failed proof is checked to the end before the first error is reported.

**Maps.** A map used to reverse its list and run four elements at a time, so
the longest of the four delayed the next group. It is now an ordinary
recursive function that forks each element beside the rest of the list. This
needs no special cost formula or scheduling event. It costs stack in
proportion to the list, less than one more debit per element and up to twice
the work for a forecast.

This is the dispatch that compiles BuildMain, in seconds, for two runs in
alternating order. Each side compiled the same source with its own compiler
and runtime. Another program was active, so the times are higher than in the
section above.

| Cells | Workers | Baseline | Parallel passes |
| ---: | ---: | ---: | ---: |
| 260 million | 1 | 18.6, 20.6 | 18.0, 19.4 |
| 260 million | 4 | 14.8, 15.2 | 12.8, 11.7 |
| 260 million | 8 | 14.1, 13.7 | 11.5, 10.8 |
| 200 million | 4 | 16.3, 16.0 | 19.4, 18.2 |
| 150 million | 4 | 22.3, 19.9 | 19.6, 18.5 |
| 150 million | 8 | 19.8, 19.8 | 18.0, 18.3 |
| 120 million | 4 | 25.2, 20.8 | 20.0, 19.1 |
| 90 million | 4 | 26.6, 24.9 | 24.4, 20.8 |

At 200 million cells four workers are slower, because the caller now finishes
alone there. The [next section](#packing-finished-tasks) fixes this.

**Many finished tasks.** Up to 1,024 elements of a map can finish before the
caller joins them, and each kept its garbage. With the new maps alone, four
workers took 13.0 to 13.9 s instead of 12.0 s on a quiet machine. A task now
collects before it finishes if it holds more than one block, which brought
that to 10.6 s. Collecting only from 8 or 32 blocks was no better.

A map of a million short elements showed another problem. In an arena of 8
million cells the waiting tasks held nearly all 976 blocks, and the caller
collected and scanned its long stack hundreds of times. It took 860 ms
instead of 96. Arenas now have at least 4,096 blocks if the cells allow it,
and it takes about as long as before.

**Small records.** The five records timed above take as long as before. MapFib
first seemed 10% slower and MapCalls 24% faster, but both have the same inner
loops at other addresses. We linked each program at 16 offsets within 64
bytes. MapFib took 40 to 47 ms and MapCalls 10 to 15 ms, before and after.
Differences of that size between compilers therefore mean little unless they
hold at several offsets.

A map gains nothing when its elements are much shorter than the clock's 4,000
debits, because each beat hands over only one of them. We mapped a counter
loop over lists with 10 million steps in total. Each time is the best of three
runs, in milliseconds, before and after the change.

| Steps per element | Elements | 1 worker | 4 workers | 8 workers |
| ---: | ---: | ---: | ---: | ---: |
| 10 | 1,000,000 | 100, 93 | 88, 92 | 90, 93 |
| 100 | 100,000 | 23.7, 25.4 | 26.3, 28.7 | 27.1, 30.1 |
| 1,000 | 10,000 | 16.8, 20.1 | 17.1, 20.2 | 18.5, 20.2 |
| 10,000 | 1,000 | 16.5, 19.0 | 13.2, 9.4 | 16.3, 9.2 |
| 100,000 | 100 | 15.5, 18.0 | 7.3, 7.2 | 8.8, 5.2 |

The difference with one worker is again within the range due to placement,
13 to 20 ms for both.

**Checks.** The three stages of a rebuild were identical, and the 1,296 runs
described above passed again. We also ran the Fibonacci step that fills the
arena 3,472 times on up to 16 workers at 100 to 70,000 cells, with a clock of
300 debits and every free cell overwritten. A sanitizer was on in 672 of those
runs. Every answer was right and nothing hung. Runs finished alone only at
4,096 cells and below.

**What we dropped.** Giving up the outlined routine as well made the longest
chain 492 million debits, because the ordinary rule only forks the first call
of an element. Assigning frame homes in a separate parallel pass before
joining the code added 5% work and lengthened the chain to 290 million.

## Packing finished tasks

With the new maps, four workers ran out of space at 200 million cells. We
printed the owner of every block at the moment the runtime gave up. The
caller was in a long map, and 1,012 finished elements waited for their joins.
Those held 10,287 of the 24,415 blocks, but only 6.3 million
live cells, 7.5% of that space. Each block had a few live cells left, so the
collector couldn't release it. The caller then dropped all of these results,
which had taken 234 of the 663 million debits.

Two changes to the runtime fix this. Compiled code stays the same.

- A finishing task moves its live cells together and releases the other
  blocks. Only its result refers to them, so nothing else needs updating.
- A caller that finishes alone keeps the results of finished tasks. It drops
  them only if it runs out of space again.

This is the self-build dispatch in seconds, for two runs in alternating
order. The first column is `5f52426`, the second `664afa5`.

| Cells | Workers | Before the parallel passes | Parallel passes | Packed |
| ---: | ---: | ---: | ---: | ---: |
| 260 million | 1 | 15.4, 18.1 | 14.9, 17.6 | 15.3, 17.6 |
| 260 million | 4 | 12.1, 14.5 | 10.2, 12.1 | 9.2, 11.2 |
| 260 million | 8 | 11.9, 13.9 | 9.4, 10.9 | 8.8, 10.4 |
| 200 million | 4 | 13.8, 16.5 | 15.9, 18.0 | 9.7, 11.6 |
| 200 million | 8 | 13.7, 15.2 | 15.1, 17.6 | 9.2, 10.9 |
| 150 million | 4 | 18.2, 20.8 | 17.8, 18.7 | 11.8, 12.5 |
| 150 million | 8 | 18.5, 20.3 | 16.2, 20.8 | 11.5, 13.4 |
| 120 million | 4 | 19.6, 21.0 | 18.3, 19.4 | 13.3, 13.4 |
| 90 million | 1 | 22.0, 22.0 | 22.3, 22.3 | 22.3, 22.3 |
| 90 million | 4 | 25.0, 26.4 | 21.7, 22.9 | 18.4, 19.6 |
| 90 million | 8 | 24.1, 24.0 | 22.1, 22.7 | 18.9, 19.0 |

The caller no longer finishes alone at 120 million cells. At 90 million it
still does, but it drops 31 to 49 million debits of work. With packing alone
it dropped 214 to 233 million there and took 23 to 28 s with four workers.
At 70 million cells several workers take as long as one, and at 60 million
32 s instead of 31. The caller's own live cells, about 55 million, are then
most of the arena. Small programs take as long as before.

**What we dropped.** Smaller blocks are the simplest way to waste less space.
Blocks of 1,024 or 256 cells were enough at 200 million, but took 13.7 and
14.6 s there with four workers, and at 150 million the caller still finished
alone.

**Checks.** We ran two programs with wide numbers and with lists as results
9,600 times on 2 to 16 workers, with a clock of 300 debits and every free
cell overwritten. For each input we first searched for the fewest cells with
which one worker succeeds. The runs used from one cell less up to 20 times
that. Each gave the same answer or refusal as one worker. The caller finished
alone in 7,277 runs and dropped finished results in 3,426. A sanitizer was on
in 1,600 of them. The 1,296 runs described above also passed. They
exposed an older race. After a record had reached its instruction limit, the
caller read the number of tasks before the other workers had stopped. It
didn't affect any answer. The caller now reads it afterwards.

## Parallel specialization and assembly

After the changes above, the longest chain of the self-build was 277 million
debits. Specialization took 69 of them and emission 59. We changed both. Debits
are in millions.

| Change | Work | Longest chain | Ratio |
| --- | ---: | ---: | ---: |
| Baseline, `90a2347` | 661 | 277 | 2.39 |
| Expand instances in waves | 664 | 248 | 2.68 |
| Assemble large arms independently | 676 | 210 | 3.22 |

**Specialization.** The specializer used to expand one instance at a time,
because each took the next free registers and instance numbers. It now
expands every instance it knows at once, then numbers the new ones they call.
The self-build has 948 instances in 9 waves. We first simulated this from the
measured cost of each instance, which predicted 37 million debits instead of
69. The compiler renames each body at the end, which adds 0.5% work.

**Assembly.** The whole pipeline is inlined into `step`, so that function has
2.5 of the 7.8 million words of code. One serial walk assembled it. Now large
arms are assembled as separate pieces. Only joining their text is serial. A
limit of 64 KB per piece shortened the chain by less than one million more
debits and added 8 million of work. With 1 MB the chain was 10 million longer.

**Debits and time.** From debits alone it seemed that four workers would gain
nothing from the second change, since emission has 367 million debits of work
and a chain of only 59. But a debit in emission takes longer than one in
specialization, and `step` took 3.2 of the 3.4 s of that phase. The chain
only shows what could limit a run. Timing each phase showed what did.

These are the dispatch times in seconds for two runs in alternating order. All
use the same runtime and compile the same source.

| Cells | Workers | Baseline | Waves | Waves and pieces |
| ---: | ---: | ---: | ---: | ---: |
| 260 million | 1 | 15.4, 15.3 | 15.4, 15.4 | 15.5, 15.5 |
| 260 million | 4 | 9.2, 9.1 | 8.5, 8.5 | 8.2, 8.2 |
| 260 million | 8 | 8.8, 8.8 | 7.9, 7.9 | 7.6, 7.4 |
| 200 million | 4 | 9.6, 9.7 | 9.3, 9.3 | 8.5, 8.2 |
| 150 million | 4 | 10.3, 10.2 | 9.5, 9.5 | 8.8, 8.7 |
| 120 million | 4 | 11.0, 13.0 | 10.3, 11.9 | 9.5, 9.3 |
| 90 million | 1 | 19.5, 21.5 | 19.5, 21.4 | 19.4, 20.8 |
| 90 million | 4 | 16.0, 19.7 | 15.0, 17.8 | 15.4, 15.7 |
| 90 million | 8 | 17.7, 19.5 | 15.7, 17.9 | 15.6, 17.8 |

Another program was active during the last rows, so they vary more. At 90
million cells the caller still finishes alone.

The table was measured before a last fix, which restored the limit on the
number of instances. We then timed the final version against the baseline
twice more. At 260 million cells it took 7.9 and 8.2 s on four workers instead
of 8.8 and 9.4, and 7.2 and 7.9 s on eight instead of 8.5 and 10.0. The second
round was noisier. In it, the run with 200 million cells took 10.5 s instead
of 10.2. In the first round it took 8.0 s instead of 9.3.

**Correction.** These runs compile the source of `90a2347`, which has 1,011
functions. The next version has 1,024. That was just enough to push `step` past
the runtime's limit on recorded forks, so it was assembled in series again. With
that source, waves and pieces took no less time than waves alone. The
[next section](#checking-modules-in-waves) removes the cause.

**Checks.** The old and new compilers return the same bytes for the self-build
at every size above, and identical objects for the 56 example and benchmark
programs that have a `step`. A new test has two arms of about 300 KB and runs
at 40 cells. When we left the numbers of the root maps in the first arm
unchanged, it failed.

**What we dropped.** An earlier version of the assembly change computed the
frame slots in parallel, but still walked every node in series afterwards. It
made the chain longer.

## Checking modules in waves

Next we looked at the checks of the modules. They took 2.9 of about 10 s on
four workers and hardly less on eight. The type checker took about 2.2 s of
that. It ran through the modules, and the definitions in each, one by one.
This table shows the self-build of `b2acbb6` in millions of debits, measured
with the new limit on forks.

| Change | Work | Longest chain | Ratio |
| --- | ---: | ---: | ---: |
| Baseline, `b2acbb6` | 679 | 211 | 3.22 |
| A type store for each top-level group | 674 | 198 | 3.41 |
| Waves of modules and groups, with the fix to maps | 675 | 156 | 4.33 |

The checks of the modules themselves went from a chain of 77 million debits to
23. They now take 1.0 s on four workers instead of 2.9, and 0.8 on eight
instead of 2.7.

**Smaller stores.** All definitions of a module used to share one type store.
Since a finished group publishes closed schemes, each group can have its own.
That alone saves 0.7% of the work.

**Maps that didn't fork.** The waves first gained nothing, although both are
ordinary maps. When an element begins with a call, its operands were computed
before the call on the tail. The compiler then no longer recognized the map,
and only paired the first call with the tail. It now does recognize it, and 39
more maps in the compiler fork. For a map over 40 elements that each make two
calls in a row, the chain went from 12,445 debits to 668. The cost is one debit
for each element.

**Long maps.** The runtime recorded at most 1,024 forks of a task. Any further
elements ran in series, with everything inside them. The compiler emits its
functions with such a map, the largest last. It now records up to 16,384 and
divides the arena into at least as many blocks if it has a million cells.
These are the times in seconds of a map over 20,000 elements of about 4,000
debits:

| Cells | One worker | Four, old limit | Four, new limit |
| ---: | ---: | ---: | ---: |
| 20 million | 0.54 | 0.45 | 0.26 |
| 200 million | 0.70 | 0.67 | 0.38 |

These are the dispatch times of the self-build in seconds, for two runs in
alternating order. Another program used about one core throughout.

| Cells | Workers | Baseline | New limit | All changes |
| ---: | ---: | ---: | ---: | ---: |
| 260 million | 1 | 17.8, 17.0 | 18.1, 17.1 | 17.8, 16.9 |
| 260 million | 4 | 10.1, 10.1 | 10.1, 9.3 | 9.2, 8.0 |
| 260 million | 8 | 9.8, 9.1 | 9.3, 8.5 | 7.4, 6.8 |
| 200 million | 4 | 10.5, 10.3 | 10.6, 9.6 | 9.1, 8.8 |
| 150 million | 4 | 10.7, 10.3 | 10.2, 10.2 | 8.9, 9.1 |
| 120 million | 4 | 11.7, 11.8 | 10.5, 10.7 | 9.2, 9.6 |
| 90 million | 4 | 17.0, 16.1 | 16.6, 16.7 | 14.5, 15.6 |
| 90 million | 8 | 18.0, 18.5 | 16.8, 15.9 | 15.4, 14.3 |

At 90 million cells the caller still finishes alone.

**Checks.** With only the changes to the type checker, the self-build and all
56 example and benchmark programs that have a `step` compile to the same bytes.
We put one to eight errors into copies of the compiler's modules. In 370 such
runs both versions reported the same first error. Of 169 source files, four get
6 more warnings about a variable that hides a definition. Those used to depend
on the order of the checks. The new map code is checked by its own tests and by
the compiler, which reproduces itself.

**What we dropped.** More blocks for the same limit, or a limit of 65,536
forks, weren't clearly better. A map longer than the limit still runs its last
elements in series. A finished task also keeps a whole block until it is
joined, so a very long map can use up a small arena.

## Lowering and sharing in parallel

We then measured the passes between the proofs and the emission. They lower
the verified program, extract repeated expressions and find the reachable
functions. They took 2.0 s on four workers, and no less on eight. These are
the times in seconds on four workers, as medians of five alternating runs with
other programs running:

| Pass | Before | After |
| --- | ---: | ---: |
| Lowering the functions | 0.32 | 0.51 |
| Lowering the entry | 0.50 | in the row above |
| Finding and extracting repeated expressions | 0.39 | 0.37 |
| Checking the depth of calls | 0.30 | in the row above |
| Finding the reachable functions | 0.42 | below 0.01 |
| All, up to the emission | 1.97 | 0.92 |

On eight workers the total goes from 2.00 to 0.84.

The longest chain of the self-build goes from 156.7 to 130.8 million debits.
The work goes from 676.5 to 671.1, and the ratio from 4.32 to 5.13.

**Memory, not debits.** The first version made these passes maps and cut
their chain in half, but it only saved 0.4 s. They read large plans that
are no longer in the cache, and cost 130 to 290 ns per debit instead of the
usual 27. Three walks over each function collected its calls. Now a single
one does, right after the function is rewritten. The search for repeated
expressions starts with the outermost ones and doesn't compare what is
inside a match.

**Short elements.** Some of the new maps still ran mostly in series. A task
hands out one waiting fork for every 4,000 debits it pays. This table shows a
map that does 20 million debits of work in elements of different sizes. The
last column is the ratio of work to the longest chain.

| Debits per element | One worker | Four | Eight | Ratio |
| ---: | ---: | ---: | ---: | ---: |
| 1,000 | 84 ms | 87 ms | 87 ms | 1.25 |
| 4,000 | 102 ms | 63 ms | 69 ms | 2.00 |
| 16,000 | 96 ms | 33 ms | 34 ms | 4.98 |
| 64,000 | 81 ms | 31 ms | 21 ms | 16.15 |

Scanning a function costs 1,700 debits on average. The compiler now maps over
groups of 32 functions in these passes. Without groups the chain is 137.4
million debits. Groups of 8 or 128 come out within 0.3 million of 32. This only
helps the compiler. Other programs still have the limit.

These are the dispatch times of the self-build in seconds, for repeated runs
in alternating order, with other programs running:

| Cells | Workers | Before | After |
| ---: | ---: | ---: | ---: |
| 260 million | 1 | 18.4, 17.6 | 17.3, 16.6 |
| 260 million | 4 | 9.6, 8.6, 9.3 | 8.4, 7.6, 7.7 |
| 260 million | 8 | 7.3, 7.5, 7.4 | 6.3, 6.1, 6.0 |
| 150 million | 4 | 9.1, 9.4, 9.8 | 8.1, 7.8, 8.7 |
| 120 million | 4 | 9.6, 9.5, 9.4 | 8.0, 8.4, 8.3 |
| 90 million | 4 | 19.7, 18.9, 17.6 | 13.5, 13.0, 13.8 |

At 90 million cells the caller still finishes alone. On a quiet machine the
gain was 5% on one worker, 12 to 16% on four and 16% on eight.

**Checks.** The old and new compilers return the same bytes for the self-build
at every size above. They also produce identical objects, executables and all
three kinds of forecast for the example and benchmark programs, 279 files in
all, and the same 66 errors for programs or modes that aren't supported.

## The scheduler and the optimizer together

The sections from [A debit clock](#a-debit-clock) up to this one were measured
before the [executable optimizer](../../docs/self-hosting.md#executable-optimization) joined the compiler.
The sections on fusion and streams were measured without the debit clock.
These are dispatch times in seconds for compiling the optimizer branch's compiler,
as medians of three alternating runs with another program running:

| Workers | Optimizer with offers and batches | Optimizer with the debit clock |
| ---: | ---: | ---: |
| 1 | 34.0 | 28.1 |
| 4 | 36.9 | 18.5 |
| 8 | 37.0 | 17.6 |

With 150 million cells instead of 260, four workers take 36.8 and 19.7 s.
With 110 million the caller finishes alone in both, after 44.1 and 30.3 s.

**The optimizer ran in series.** The self-build now costs 1,082 million
debits, up from 671. Its longest chain grew from 131 to 527 million, so
the ratio fell from 5.13 to 2.05. The optimizer accounts for 331 million of
that chain. It went through the functions in dependency order and passed
rules, layouts and the next free number along. The [next section](#optimizing-in-waves) changes that. One recursive group of the
new code adds a proof of 63 million. Fusion isn't the reason. A compiler
built without it has the same ratio within 3%.

**Maps.** A map over `n` elements used to take `3 + 2n + n/4 + n%4` debits
in batches of four, plus the elements. It now takes `2 + 3n`. It also saves
`n` cells, because it no longer reverses its input first, but uses a stack
frame per element.

**Streams.** Commits still visit only new and released cells. Freed cells go
back as short runs, which cost a call to reuse. On the
[edit benchmark](#where-the-host-spends-time) with 1,024 leaves, an edit of the
cached tree takes 2.2 µs instead of 1.7. The plain fold takes 23 µs instead of 30.

## Optimizing in waves

The optimizer now handles the components of a program in
[waves](../../docs/self-hosting.md#executable-optimization), so
unrelated ones run in parallel. These are dispatch times in seconds for the
request of the previous section, as medians of three alternating runs with
260 million cells and nothing else running:

| Workers | One component at a time | Waves |
| ---: | ---: | ---: |
| 1 | 25.9 | 25.0 |
| 4 | 16.8 | 13.2 |
| 8 | 16.1 | 12.0 |

The steps below were added one after another. The numbers are millions of debits
for the same request:

| Version | Longest chain | Total work | Ratio |
| --- | ---: | ---: | ---: |
| One component at a time | 527 | 1,082 | 2.05 |
| Waves, with components paired with their index by `zip` | 521 | 1,097 | 2.11 |
| Waves, using the position that `waves` returns | 400 | 1,097 | 2.75 |
| Demands stored on the bindings | 333 | 1,047 | 3.15 |

**Waves alone gained almost nothing.** Fusion combined `zip` with the map over a
wave. The result is a loop over two lists. When its function makes several calls,
the element needs a routine of its own to be forked, and only a map over
one list gets one. A small example shows the same. `two` makes three calls in a row, and
each version applies it to 40 elements:

| Expression | Work divided by longest chain |
| --- | ---: |
| `map (\x -> two x 3) xs` | 35.3 |
| `map (\(x,y) -> two x y) (zip xs ys)` | 2.6 |
| `zipWith two xs ys` | 2.6 |

With a function that makes a single call, the zipped version forks as
well as the map. Outlining the element of a loop over several lists would
fix this for all programs. The optimizer avoids the zip instead, since
`waves` already returns a position with each component.

**Demands.** The analysis used to pass one map of all registers through the
arms of each decision. Now a binding carries its own demand, and the map only holds
registers bound further out. The output is the same, byte for byte.

**Duplicates.** Components in one wave can't share what they generate. The
self-build ended up with 112 fused loops instead of 90, and 18 result variants
instead of 5. The compiler now merges identical ones at the end, which brings
back the old numbers and doesn't lengthen the chain. Encoding all of them for
the comparison had added 10 million debits. It now only encodes
those with the same origin.

**Memory.** At 170 million cells both versions finish in parallel. At 150 million
either one can run out in some runs and finish on one worker.

**The entry's constants come next.** Of the 164,798 lines in the
compiler's own entry, 130,216 build pairs of constants, and only 5,551 of
those pairs are distinct. Every pass has to walk all of them. In the optimizer
the entry takes about 40 of the remaining 137 million debits on the chain.

## A register convention

We compared the compiler at `4a3e152` with the
[new code generator](../../docs/self-hosting.md#a-register-convention-for-generated-code)
on a Ryzen 7 7840HS. Both executables come from the **same** BuildMain sources,
those of `4a3e152`, so only the generated code and the runtime differ. Each
compiled the same serialized self-build request, and their replies were
identical. Times are medians of three alternating runs, which agreed within 1%.

| Self-build request | Before | After | Ratio |
| --- | ---: | ---: | ---: |
| One worker (s) | 26.8 | 13.3 | 2.01× |
| Eight workers (s) | 12.4 | 7.1 | 1.75× |
| Instructions (billions) | 316 | 141 | 2.23× |
| Cycles (billions) | 114.8 | 59.2 | 1.94× |
| Instruction cache misses (millions) | 207 | 25 | 8.3× |
| Data cache misses (millions) | 1,334 | 1,130 | 1.18× |
| Branch misses (millions) | 205 | 114 | 1.80× |
| Executable (MB) | 37.4 | 15.1 | 2.48× |

The debits went from 1,011,298,558 to 1,011,298,566. The remaining time is mostly spent
waiting for memory, so faster arithmetic would gain little here.

The dispatch benchmarks give medians in nanoseconds, pinned to one CPU. Fresh
cells fell to one for every step, the pair that holds the result.

| Step | Before | After | Speedup | After / direct C |
| --- | ---: | ---: | ---: | ---: |
| CheckedCounter | 10.5 | 7.0 | 1.49× | 2.38× |
| SumList | 2,343 | 1,474 | 1.59× | 1.03× |
| Length | 1,957 | 1,269 | 1.54× | 1.18× |
| TailLength | 1,904 | 1,259 | 1.51× | 1.18× |
| Mix | 3,267 | 3,201 | 1.02× | 1.01× |
| Split | 3,405 | 3,745 | 0.91× | 1.12× |
| Fib | 9,495 | 5,601 | 1.70× | 10.51× |

Gcd varied between 40 and 63 ns from run to run in the new version and 54 and
64 ns in the old one, and Tree takes under 10 ns in both, so we draw no conclusion
from either. **Split got about 10% slower** in every run. Its loop has fewer
instructions than before and the same chain of dependencies through one
64-bit division. Moving the code by 16, 32 or 48 bytes changed nothing. The difference
is about two cycles per iteration, and we have not found its cause.

Full text records gained less, since parsing and printing dominate. SumList went
from 18.4 to 17.1 µs, Length from 17.5 to 16.8 µs and Gcd stayed at 0.20 µs.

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

The rest of this section describes the scheduler before the
[debit clock](#a-debit-clock). It sampled both operand vectors of a pair,
following at most seven links per operand. It required remaining credits,
two free regions and a task slot. An early run compiling Tree with BuildMain exposed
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

These measurements predate the [debit clock](#a-debit-clock). That
scheduler backed off per target. [MapCalls](MapCalls.tel)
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

[MapFib](MapFib.tel) maps over four different Fibonacci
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

Since maps [fork every element](#parallel-compiler-passes), the step takes
two more debits and the forecasts take 853 and 877.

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
  printf '18\n24\n' | "$work/$step" --state 42 --jobs 4 --parallel-stats --instructions 2100
done
```

To reproduce the full trace, use the older compiler and replace
`--instructions 2100` with `--instructions 450000000 --cells 24000000`.
Maps now [fork every element](#parallel-compiler-passes). This adds two
debits of work, and the forecasts take 1,982 and 2,006 debits.
At input 24 the map exposes 710,647 forks. Four rolling windows handle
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

[MapCalls](MapCalls.tel) applies `spin n` to eight seeds. Each lane
returns its seed plus `n` in `n+2` debits. With state 42 and four
workers, the forecasts give `8*n+43` work, `n+20` span, eight forks and
depth eight. The table measures the predictors' own instruction debits.
The last column of each pair includes the
[change to maps](#parallel-compiler-passes), which doubled it.

| Trips per lane | Cost at `148f368` | Cost now | Span at `148f368` | Span now |
| ---: | ---: | ---: | ---: | ---: |
| 0 | 1,323 | 2,119 | 2,344 | 3,881 |
| 1 | 1,603 | 2,111 | 2,624 | 3,873 |
| 1,000 | 289,315 | 2,111 | 290,336 | 3,877 |
| 1 trillion | unmeasured | 2,111 | unmeasured | 3,885 |

```sh
work=$(mktemp -d)
for mode in native-cost native-span; do
  telomare compile bench/native/MapCalls.tel --emit "$mode" -o "$work/$mode"
  printf '0\n1\n1000\n1000000000000\n' |
    "$work/$mode" --state 42 --jobs 4 --parallel-stats --instructions 4000
done
```

The [counter summary](../../proofs/native-recursion.md#constant-increments)
replaces the loop inside each callback. Both predictors still visit
all eight lanes. At zero the argument tuples compress further and
the fresh charge falls from 51 to 43 cells. All the additions in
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
frames in the fresh cell counts. They also predate the
[debit clock](#a-debit-clock), which replaced offers, loans
and four-lane batches, so they no longer describe how work is shared. Each callback ran 100,000 iterations at base 10. Times are milliseconds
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
