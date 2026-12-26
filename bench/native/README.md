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
compares two algorithms. Use [SelectedTree](SelectedTree.tel) to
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
times a complete input/output exchange. SelectedTree and Fib use one million
cells. FibBatches uses 110,000. The script prints
scheduling counters from a separate run. Each median
uses 15 records after three warm-ups.

The original Tree timings below predate boundary size reuse. The script
now uses [SelectedTree](SelectedTree.tel) to keep the traversal.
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

The historical tree columns used Tree before size reuse. The current
columns use SelectedTree with the same traversal.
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
and the input otherwise. Its selected argument keeps the recursive walk.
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
telomare compile bench/native/SelectedTree.tel --emit native-span -o "$work/span"
telomare compile bench/native/SelectedTree.tel --emit native-cost -o "$work/cost"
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
