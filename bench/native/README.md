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

## Reference run

These results predate [inline arithmetic](#inline-arithmetic). The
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

## Parallel records

Run `python3 bench/native/parallel.py` from the repository root. Set
`TELOMARE` or `COMPILER` as above. The script starts one persistent
process per worker count, rotates the order, checks every output and
times a complete input/output exchange. Tree and Fib use one million
cells. FibBatches uses 110,000. The script prints
scheduling counters from a separate run. Each median
uses 15 records after three warm-ups.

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

The cell counts in the sections below date from before the separate
stack. They include two cells for every frame of these examples. The
debits have not changed.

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
| [Tree](Tree.tel) | 1,000 | 288,095 | 19 | 2,004 | 7 |

The conditional and direct Fibonacci steps both fit in 34 cells.
The [tree rule](../../proofs/native-recursion.md#space-for-structural-counts)
uses the compressed continuation stack on this numeral input. Its
fresh bound remains 2,001. With `--jobs 4` the reserve remains 2,004.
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

The Tree predictor reads the input size already supplied by the host.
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

[Tree](Tree.tel) counts both children of every pair. With state 42,
the first two inputs below both cost 4,095 step debits and expose
1,023 forks. The [shape summary](../../proofs/native-recursion.md#tree-height-and-live-frames)
counts a numeric subtree as a right chain of known height. Ordinary
pairs add one level to each child's path.

| Input | Depth | Span | Span predictor debits at `b8341af` | Span predictor debits now | Old serial reserve | Serial reserve now |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Balanced, 1,023 nodes | 10 | 23 | 519,348 | 2,211 | 2,562 | 536 |
| Numeral 1,023 | 1,023 | 2,049 | 521,918 | 167 | 7 | 7 |
| Numeral 1 trillion | 1 trillion | 2,000,000,000,003 | unmeasured | 167 | 7 | 7 |

Use four workers for `native-span` and one for the `native-cost`
reserve. The predictor's own debit count appears in `--parallel-stats`.

```sh
work=$(mktemp -d)
awk 'BEGIN { x = "0"; for (i=0; i<10; i++) x = "(" x "," x ")"; print x }' > "$work/trees"
printf '1023\n1000000000000\n' >> "$work/trees"
telomare compile bench/native/Tree.tel --emit native-span -o "$work/span"
telomare compile bench/native/Tree.tel --emit native-cost -o "$work/cost"
"$work/span" --state 42 --jobs 4 --parallel-stats --instructions 3000 < "$work/trees"
"$work/cost" --state 42 --jobs 1 --parallel-stats --instructions 3000 < "$work/trees"
```

To compare with the previous compiler, omit the trillion-node input
and raise the instruction limit to 600,000. The seven span fields
agree for both smaller inputs. For the balanced tree the tighter
serial reserve costs more to predict. The memory predictor now
spends 2,063 debits instead of 1,552. The linked step runs in the
predicted 536 cells, including 511 ordinary input cells and at most
20 live stack cells.

Size and height alone cannot determine allocation. The numeral `3`
and `(0,(1,0))` both have three nodes and height three, but their
fresh charges are 7 and 11 cells. The inner pair in the second
input must save a nonempty sibling, preventing the two frame links
from compressing on that descent.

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

On the list of ones, counting inherited cells costs two extra visits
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

Each ordinary link costs one visit to save the head and one to
consume it, plus the two visits for inherited storage. On the last
input, `foldr` takes 24 cost predictor debits and 138 span predictor
debits. When frames were cells, saving seven first made all trillion
subsequent frames ordinary, and the step needed a trillion cells. Now the
trillion zero heads share one stack word.
