# How many competing predictors can the interpreter skip?

The [resource bounds](../docs/optimization.md#skipping-predictors-for-competing-plans)
eliminated 271 of 400 predictor calls across these streams. All 160 records
gave the same choices, rejections and outputs as full selection.

Run the [comparison](PlanSelection.py) from the repository root with
Python 3 and Cabal.

```sh
cabal build exe:newlang
python3 experiments/PlanSelection.py
```

Each row uses 20 records and two fresh interpreter processes with
`--proof-opt --model digits --measure` and the indicated ceilings. The control adds
`--cost` to request every report. Times sum setup and per-record
selection, including any deferred predictor preparation. They exclude
source compilation, printing and execution of the chosen step. These
are elapsed times from one local run with GHC 9.12.4.

| Program | Ceilings | Rejections | Calls made / full | With proofs (ms) | Control (ms) |
| --- | --- | ---: | ---: | ---: | ---: |
| Relay | Time 10,000 | 0 | 0 / 40 | 2.57 | 13.71 |
| Projections | Time 10,000 | 0 | 20 / 40 | 16.99 | 38.09 |
| Projections | Time 150 | 8 | 12 / 40 | 11.83 | 34.26 |
| Tradeoffs | Time 800 | 5 | 30 / 80 | 126.21 | 172.71 |
| Relay | Space 100, allocation 100 | 0 | 0 / 40 | 2.60 | 13.46 |
| Projections | Space 12 | 16 | 20 / 40 | 24.87 | 33.52 |
| Projections | Allocation 124 | 8 | 12 / 40 | 12.07 | 33.32 |
| Tradeoffs | Space 71, allocation 395 | 5 | 35 / 80 | 175.35 | 173.27 |

* **Relay** removes an identity map. For these inputs the rewrite's
  upper bound beats the original traversal's mandatory work.
* **Projections** fuses two maps. With either time limit the interpreter
  evaluated only the fused predictor on admitted records. The tighter
  time limit and both storage runs use the same inputs. For 8 and 64,
  the accumulator plus the reserve exceeds the space ceiling. Mandatory
  allocations also exceed the allocation ceiling.

## What changed for Tradeoffs?

The previous traversal analysis needed all 160 calls across the two
Tradeoffs streams. The [extended proof](../proofs/symbolic-bounds.md#mandatory-traversal-work)
follows literal lists and loops that carry an environment. It also
counts mandatory branch and exit work. The same streams now require
65 calls. Each run repeats this sequence five times.

| Input | Predictors at time 800 | Predictors at space 71, allocation 395 |
| --- | --- | --- |
| `[]` | 1, 3 | 1, 3 |
| `[1,2]` | 1, 2, 3 | 0, 1, 2, 3 |
| `2` | 1 | 1 |
| `8` | None | None |

Under the storage ceilings, plan 2 wins on `[1,2]` because the faster
plan 1 exceeds the space limit. This record forces preparation of all
four predictors. Even with 45 calls skipped, the storage run took
about 2 ms longer than the control on this short stream. With the time
ceiling alone, plan 0 never needs preparation.

## How much time goes into preparation?

The original plan's allocation predictor contains 910,882 Core nodes
before simplification and 910,546 afterward. The interpreter now prepares
the generated Core directly when no store is requested. Builds and
stored predictors still use the simplified form.

To isolate setup, supply a copy of the previous executable. The comparison
runs both versions five times with `--cost` on the 20-record Tradeoffs
stream at space 71 and allocation 395. It checks every plan's report,
frontier, decision and output. Each fresh process prepares all four
predictors before reading input.

```sh
python3 experiments/PlanSelection.py --previous /path/to/previous/newlang
```

| Interpreter | Median setup (ms) | Median total selection for 20 records (ms) |
| --- | ---: | ---: |
| Simplifying each predictor | 2,149.03 | 193.34 |
| Preparing generated Core directly | 173.52 | 185.60 |

Setup was 12.4 times faster on this machine. The change mainly benefits
short streams. For longer streams the per-record evaluation cost grows
while preparation is paid once.

## What changed per record?

The next comparison starts from the direct preparation version above.
The first version compiled five fixed accounting helpers from their
Core definitions when building the executable. These helpers construct
and project storage descriptions and combine reports for pairs and
sequences. They apply to saved cost programs too.

The same `--previous` command also runs three 200-record streams. Each
entry is the median of five total selection times divided by 200. Setup
is excluded. Both executables use `--cost` to force every predictor on
every record, so no speedup comes from pruning. All report fields,
frontiers, choices and outputs agreed.

| Program | Repeated inputs | Predictors per record | Before (ms/record) | Compiled helpers (ms/record) | Speedup |
| --- | --- | ---: | ---: | ---: | ---: |
| Tradeoffs | `[]`, `[1,2]`, `2`, `8` | 4 | 10.831 | 1.892 | 5.7× |
| Projections | `1`, `2`, `8`, `16` | 2 | 2.391 | 0.612 | 3.9× |
| Length | `32` | 1 | 3.638 | 1.039 | 3.5× |

Tradeoffs kept the storage ceilings above. Projections and Length used
a time ceiling of 10,000. The ratios measure the interpreter's prediction
and selection work on these specific streams. They exclude execution of
the selected step.

## Accelerating repeat accounting

The interpreter now compiles the fixed accounting around a repeat's
body, recognizes complete conditional branches and computes digit
thresholds directly. The [compiler notes](../docs/compiler.md) describe
how the interpreter matches these definitions.

This comparison reran the same 200-record streams against the version
with five compiled helpers. Both versions produced identical reports,
frontiers, decisions and outputs with `--cost`. Setup and selection
times are separate medians over five runs. Speedups cover selection
alone, excluding setup and execution of the chosen step.

| Program | Previous setup (ms) | New setup (ms) | Previous (ms/record) | New (ms/record) | Speedup |
| --- | ---: | ---: | ---: | ---: | ---: |
| Tradeoffs | 153.00 | 150.46 | 1.904 | 1.190 | 1.60× |
| Projections | 19.98 | 20.79 | 0.622 | 0.327 | 1.90× |
| Length | 7.79 | 7.58 | 1.043 | 0.501 | 2.08× |

On the 20-record Tradeoffs stream, median selection fell from 39.07 ms
to 23.39 ms. Preparing all four predictors still took 150.82 ms.
