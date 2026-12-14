# Is the arena ready to become the default?

**Keep the interpreter as the default for now.** The packaged arena
can run real programs and enforce explicit runtime limits. The next
milestone should be one complete arena admission path. Most recent
optimizations improve the experimental predictor, which ordinary
`newlang run` never invokes.

## Status since the integration review

| Area | Evidence | Remaining work |
|---|---|---|
| Execution and state | The [packaged engine](ArenaIntegration.md) supports source and saved core, all six intrinsics, precise roots, shared state, seeds, rollback and output acknowledgement. | Expand differential coverage to generated whole programs and longer state histories. Keep the interpreter as an independent oracle. |
| Dispatch prediction | The [core generator](BlockPrediction.hs) covers scheduled operations, branches and nested repeats. [Word16Width](WidthStudy.md) passed 21,588 serialized repeat comparisons. | Bind a production predictor to the same prepared plan and configuration. Justify the local accounting rules and termination for every valid boundary. |
| Capacity | In the [window study](SumWindowStudy.md), root sums plus the cumulative check covered 13 of 13 cases at 65,536 cells but only 5 of 13 at 512. | Join dispatch accounting to staging, result delivery, collection and the predictor's own requirements. Evaluate conservative refusals separately from unsound admissions. |
| Reports and budgets | The arena has instruction, cell, bank and host limits. Its structural work score has no physical calibration. | Publish time and space rules, versioned schema, physical units and four conversion constants under [§§14–15](../spec.txt). Include management, reserved storage and reclamation. Validate the correspondence to the implementation. |
| User-facing compatibility | The [CLI](../app/Options.hs) deliberately separates runtime limits from interpreter cost options. | Specify behavior for existing cost flags, model selection, finite defaults, input syntax and refusal recovery before switching. Preserve the meaning of existing budgets. |

All four Cabal suites passed during this review. The arena suite included
472 fixture advances across 26 programs, plus forced collection, arithmetic,
refusal and recovery checks. Passing samples cannot establish universal
conformance. The physical accounting requirements also deserve a separate
audit for any backend claiming conformance.

## What users pay today

Median elapsed milliseconds per batch, lower is better. Each run uses a
fresh CLI process on a source file with no cost report or budget. Reference
is today's default. Digits enables the interpreter's arithmetic intrinsics,
making it a useful comparison with the arena. The last column changes only
the arena parser limit from 65,536 slots to 128.

| Workload | Records | Reference | Digits | Arena | Arena with 128 slots |
|---|---:|---:|---:|---:|---:|
| Counter, add one | 30,000 | 36.38 | 33.92 | 786.49 | 74.87 |
| GCD (55, 34) | 1,500 | 18.56 | 7.01 | 47.71 | 10.45 |
| Sum 1 through 16 | 3,000 | 127.65 | 35.35 | 115.14 | 43.05 |
| Stateful reverse, 64 items | 2,000 | 61.91 | 61.99 | 139.31 | 89.50 |
| Fibonacci 7 | 1,000 | 48.82 | 20.20 | 55.45 | 30.19 |

The [driver](run-default-study.sh) rotates the four configurations over
eight rounds after a warmup. All 160 timed batches produced byte-identical
stdout for their workload. [Raw elapsed times](DefaultStudy.csv) include
startup, compilation, parsing, execution, collection and output to a file.
The local GHC version was 9.12.4.20261102. These small, repeated inputs
do not measure peak memory, large arithmetic, tight capacities or tail
latency. The 128-slot setting would reject some otherwise valid records.

[Boundary.parse](../arena/Backend/Arena/Boundary.hs) allocates and
initializes two arrays per call, one byte and eight bytes per slot.
At the default limit that is 576 KiB per record. The parser setting
alone changed counter time by a factor of 10.5. Even with 128 slots the
arena trailed Digits on all five batches. Measure the rest of the record
path separately before attributing the remaining gap to dispatch.

## Recommended order

The [execution study](ExecutionStudy.md) follows up on parser reuse
and reports the new CLI comparison. The figures above are the baseline.

1. Reuse parser workspace within each serialized session while preserving
   the configured limit. Verify that prefixes, refusals, exceptions and
   seed loading never expose stale entries. Repeat the CLI comparison at
   the original limits. Separate dispatch from input, output and cleanup.
2. Demonstrate end-to-end admission for a fixed arena configuration.
   Begin with a conservative cumulative allocation check and no dispatch
   collection on admitted records. Exercise all [three counterexamples](ArenaConformance.md)
   involving shared state, unreclaimed input and output conversion.
   Require successful delivery for every admitted record given working
   I/O. Check actual refusals against the forecast in the test harness.
   Add window accounting where the conservative check excludes useful work.
3. Complete the model and physical accounting. Make room for prediction
   itself. An interrupted prediction gives no budget verdict. Test saved
   reports against the selected plan and reject incompatible profiles.
4. Revisit the default with representative workloads, end-to-end budgets
   and explicit compatibility tests. Keep explicit interpreter selection
   for differential testing and existing model semantics.

~~~sh
cabal test --offline all
cabal build --offline exe:newlang
bash experiments/run-default-study.sh > /tmp/default-study.csv
~~~
