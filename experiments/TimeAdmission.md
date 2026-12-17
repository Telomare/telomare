# When does a time formula save work?

The [interpreter](../docs/optimization.md#skipping-prediction-with-a-time-bound)
skipped prediction on 142 of 183 records in this sample. Upper bounds
admitted 127 records and lower bounds rejected 15. All decisions and
outputs agreed with full prediction. Each shortcut was also checked
against the control's time report, including the direction of the bound.

Run the [comparison](TimeAdmission.py) from the repository root with
Python 3 and Cabal.

```sh
cabal build exe:newlang
python3 experiments/TimeAdmission.py
```

Each row compares two fresh processes running the same stream under
`--model digits --measure --max-time N`. The control adds `--cost` to
force full prediction. Times sum the interpreter's setup and selection
timers, including any deferred predictor preparation on the first miss.
They exclude source compilation, diagnostics and step execution. These
are elapsed times from one local run with GHC 9.12.4.

| Stream | Limit | Early admissions | Early rejections | Full predictions | With shortcuts (ms) | Control (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Length, repeated 256 | 168,272 | 21 | 0 | 0 | 2.34 | 83.20 |
| Length, repeated 256 | 45,254 | 21 | 0 | 0 | 2.35 | 84.45 |
| Length, repeated 256 | 26,934 | 0 | 0 | 21 | 84.78 | 82.91 |
| Length, mixed | 10,000 | 30 | 10 | 0 | 2.43 | 43.82 |
| DualCount | 2,272 | 25 | 5 | 0 | 2.46 | 22.06 |
| Window | 23 | 30 | 0 | 20 | 1.68 | 1.47 |

For repeated 256 at 45,254, median selection took 2.21 µs
with the formula and 3.60 ms with the predictor. At 26,934
every record needed full prediction. The bound checks added work and the run was
slightly slower. Small timing differences can vary across runs.

## What improved with separate state and input sizes?

The original shortcut used the all-inputs formula alone. Across the
five original rows (omitting the new 45,254 case), it skipped 86 of 162
predictions. The [refined analysis](../proofs/symbolic-bounds.md#time-bounds-for-one-record)
skipped 106. On the new row it skipped all 21 predictions where the
original shortcut skipped none.

For mixed Length, the previous bound admitted four of every eight inputs.
The tighter bound also admits 32 and 64.

## What did the lower bound add?

For mixed Length, [mandatory traversal work](../proofs/symbolic-bounds.md#mandatory-traversal-work)
proves that inputs 128 and 256 need at least 10,151 and 22,055 time units.
This accounts for all ten rejections, with median selection time 1.92 µs.
DualCount also rejects all five over-budget inputs early. Both streams
avoid preparing the fallback predictor. Window still needs full prediction
for 20 records, all of which fit the limit.
