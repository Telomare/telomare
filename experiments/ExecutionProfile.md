# Where arena execution spends time

**Target Haskell allocation in the dispatcher first.** At the default
capacity, even the longer Fibonacci case needed just the commit collection.
The machine spent most of its time executing the tape, including creating
pairs. For reverse, also investigate exact node counting and output
preflight. The [dispatcher study](DispatcherStudy.md) describes the
optimization subsequently integrated into the arena.

## How much of a step is the tape?

The [uninstrumented measurements](ExecutionProfile.csv) are median CPU
microseconds per call. Both engines have arithmetic intrinsics enabled.
The last column includes in-memory input, execution, output to a null
sink, commit and collection. The [earlier study](ExecutionStudy.md)
measures elapsed time for the complete CLI, including file I/O.

| Case | Instructions | Prepared interpreter | Prepared arena | Arena session |
|---|---:|---:|---:|---:|
| Reverse 64 | 849 | 4.18 | 9.47 | 22.79 |
| Fibonacci 7 | 1,721 | 15.79 | 21.23 | 22.90 |
| Fibonacci 14 | 49,479 | 448.11 | 603.33 | 649.56 |
| Sum 16 | 633 | 4.67 | 7.00 | 8.93 |
| GCD (55, 34) | 125 | 0.82 | 1.53 | 2.15 |
| Counter | 7 | 0.055 | 0.097 | 0.45 |
| Wide GCD | 34 | 0.29 | 4.06 | 8.01 |

Prepared arena execution accounts for roughly 93% of session time on
Fibonacci and 42% on reverse. These ratios compare separate measurements.
At 128 cells Fibonacci 7 performed four session collections instead of
one and took 23.95 µs. Wide GCD divides 2^128 − 1 by 2^64 + 1. It is
a useful case where counting instructions hides expensive arithmetic.

## Where the time goes

The [CLI profiles](ExecutionCentres.csv) use a separate GHC profiling
build. Percentages are shares of attributed CPU samples. Allocation here
means the machine's cell allocator during dispatch. Arithmetic includes
operand traversal and primitive work apart from that allocator. Remaining
dispatch includes control, frame access, projections and pair handling.
Collection includes the boundary sweep. The omitted columns include
mark clearing, session bookkeeping and CLI handling.

| Case | Dispatch remainder | Allocate | Arithmetic | Collect | Count nodes | Parse | Format |
|---|---:|---:|---:|---:|---:|---:|---:|
| Reverse 64 | 14.7 | 7.0 | 0 | 6.9 | 25.3 | 7.0 | 33.4 |
| Fibonacci 7 | 55.0 | 25.6 | 10.6 | 6.4 | <0.1 | 0.1 | 0.3 |
| Fibonacci 14 | 53.3 | 27.6 | 11.5 | 6.6 | 0 | <0.1 | <0.1 |
| Fibonacci 7, 128 cells | 50.4 | 23.5 | 9.8 | 14.4 | <0.1 | 0.2 | 0.3 |
| Sum 16 | 40.8 | 18.0 | 5.0 | 5.8 | 15.0 | 6.7 | 0.7 |
| Wide GCD | 8.2 | 2.8 | 46.7 | 3.2 | 4.5 | 10.3 | 13.2 |

Profiling changes optimization and allocation behavior. Use these shares
to locate expensive paths, not as multipliers for the uninstrumented
timings. In particular, callback work can be attributed to its caller.
Formatting includes preflight and emission. The [aggregation](ExecutionCentres.jq)
charges each sample once to the nearest recognized operation, excluding
unattributed samples such as program startup and profiler overhead.

## Why investigate the dispatcher?

The [driver](ExecutionProfile.hs) includes three loops of 2,048 iterations.
The first executes just the back edge in the loop. The others execute
one Cons and one back edge per iteration. With a zero head, Cons increments
an immediate. With a one head it creates a pair. No dispatch collections
occur in any of these timings.

| Loop | Instructions | Arena cells created | Haskell heap bytes | Prepared µs |
|---|---:|---:|---:|---:|
| Back only | 2,056 | 0 | 328,312 | 22.92 |
| Compressed | 4,104 | 0 | 557,688 | 40.75 |
| Pairs | 4,104 | 2,048 | 803,564 | 69.20 |

The pair path adds about 14 ns per iteration relative to the compressed
path. Even the back edge alone allocates about 160 Haskell bytes per
iteration. GHC's final STG for the dispatcher shows boxing and construction
of the protected root list and allocation context before the tail call.
Two temporary builds tested how much of this work can be avoided.

* A [direct decrement](ExecutionFuel.csv) for positive immediate fuel
  saved 112 Haskell bytes per iteration on the back-only loop and cut
  its time to 16.81 µs. It had little impact on the real programs.
* [Inlining cons and tailV](ExecutionInline.csv) let GHC specialize more
  call sites. Prepared reverse fell from 9.47 to 7.87 µs and Fibonacci
  14 from 603 to 569 µs. Haskell allocation in the latter fell from
  5.45 MB to 4.33 MB per call. Neither variant closed the interpreter gap.

The next experiment should compare these changes against a dispatcher
that constructs protection information only on paths that can allocate.
Preserve the existing tape and instruction accounting, then test forced
collection, wide operands, tight budgets, executable size and whole CLI
time before adopting a change.
The [dispatcher study](DispatcherStudy.md) tests these changes on
temporary builds and compares complete session traces.

## Method and checks

The release driver uses seven samples of at least 12 ms each, reusing
the prepared code and forcing the interpreter's strict values. The
arena starts each burst with a preloaded boundary. Heap reset and
reclamation between bursts are outside timing. A separate check verifies
that the burst fits without collection. The 128-cell row repeats the
same prepared baseline and changes only session capacity. Thread allocation
counters measure Haskell heap traffic, distinct from arena cells and peak
live memory. Reverse starts with the previous reversed list as state.
Counter sessions advance from 1,000 while the prepared input stays fixed.

For each case the driver checks the forecast against the interpreter,
requires success at the exact instruction count and refusal one below,
compares the complete flat result and checks the first session output.
Both experimental builds reproduced all instruction, cell and collection
counts. All eight profiled CLI streams matched the digits interpreter
byte for byte. The profiling build uses GHC 9.12.4.20261102 with 100 µs
sampling, profiling libraries and jq. The optional controls build from
temporary copies of the pre-integration Machine.hs. Use `baseline` to
repeat the original timing run. The default timing mode and `centres`
profile the current production machine.

~~~sh
cabal build --offline exe:newlang
sh experiments/run-execution-profile.sh baseline > /tmp/baseline.csv
sh experiments/run-execution-profile.sh > /tmp/timing.csv
sh experiments/run-execution-profile.sh centres > /tmp/centres.csv
sh experiments/run-execution-profile.sh fuel > /tmp/fuel.csv
sh experiments/run-execution-profile.sh inline > /tmp/inline.csv
~~~
