# How far is native execution from hand-written C?

Run from the repository root on x86-64 Linux with Cabal, a C compiler and
GNU ld. The script builds the CLI, compiles each program to an object and
links all variants to the same arena runtime.

```sh
bench/native/run.sh
```

| Variable | Effect |
| --- | --- |
| `COMPILER` | A trusted native compiler, to compare revisions. The default is the [CLI's choice](../../docs/execution.md#choosing-a-compiler) |
| `TELOMARE` | An existing CLI instead of the one Cabal builds |
| `CC` | The C compiler |
| `CPU` | The logical CPU to pin the timed processes to, with `taskset` |
| `SAMPLES=1` | Also print each dispatch sample, in the order case, round, native, helpers, direct |

[Experiments with generated code](EXPERIMENTS.md) records what earlier
revisions measured and what we tried.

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

## Results

Measured in December 2026 on a Ryzen 9 9950X with GCC 16.2, pinned to one CPU.
Times are median nanoseconds per dispatch.

| Program | Native | Helpers | Direct C | Native / direct | Debits |
| --- | ---: | ---: | ---: | ---: | ---: |
| [CheckedCounter](../../examples/surface/CheckedCounter.tel) | 5.4 | 5.3 | 2.1 | 2.61× | 1 |
| [Gcd](../../examples/surface/Gcd.tel) | 45.6 | 119.9 | 34.3 | 1.33× | 22 |
| [SumList](../../examples/surface/SumList.tel), 1,000 elements | 1,038 | 2,745 | 1,150 | 0.90× | 1,003 |
| [Length](../../examples/surface/Length.tel), 1,000 elements | 977 | 2,694 | 958 | 1.02× | 1,003 |
| [TailLength](TailLength.tel), with an accumulator | 980 | 2,685 | 957 | 1.02× | 1,003 |
| [Mix](Mix.tel), remainders in a loop | 2,962 | 13,880 | 2,840 | 1.04× | 1,003 |
| [Split](Split.tel), quotients and remainders | 3,170 | 19,092 | 3,026 | 1.05× | 1,003 |
| [Tree](Tree.tel), 1,023 pairs | 5.0 | 6,031 | 434 | 0.01× | 1 |
| [Fib](Fib.tel), 15 with both calls | 4,279 | 12,464 | 360 | 11.90× | 3,947 |

| Full record | Native | Direct C | Native / direct |
| --- | ---: | ---: | ---: |
| Gcd | 161 | 144 | 1.12× |
| SumList | 11,403 | 11,447 | 1.00× |
| Length | 11,302 | 11,206 | 1.01× |

* **Loops run as fast as C.** Every program allocates only its result, and the
  meter costs a few percent at most.
* **Tree does not walk.** The compiler sees that the count is a size the host
  already knows. [Subtree](Subtree.tel) exercises the traversal.
* **Branching recursion is where C is ahead.** GCC unrolls several levels of
  the recursion in Fib. In the control build, which forbids that, the gap is
  2.3×. The rest is the meter and the frames that let a call suspend.
* **Records cost more than steps.** Parsing 1,000 elements takes ten times as
  long as adding them.

All steps use one arena cell and small numerals, so this says nothing about
wide arithmetic, collections or memory pressure. The compiler's own
[self-build](EXPERIMENTS.md#a-register-convention) covers those.
