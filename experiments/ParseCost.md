# Wide input, decimal conversion and link sensitivity

[Rotation](Reuse.md) still looks worthwhile for division. The [list
regression](DivisionPath.md) survives removing wide decimal conversion
and varies with the executable. Investigate the character input path next.
Keep the strict conversion experiment separate until the cost of reading
input is better understood.

## Which work is necessary for the slowdown?

[In memory](ParseCostMicroSummary.csv), parsing 32 identical 1024-bit
numbers took 139.79 µs on baseline and 142.15 µs with rotation. Both
allocated 1,081,630 host bytes per list. Replaying just the arithmetic
on the same numbers took 65.28 and 64.49 µs. The [harness](ParseCost.hs)
loads the immediate prefix, appends the overflow digit and then groups
of up to nine digits. Precomputed chunks exclude digit recognition,
delivery, final arena storage and punctuation. Both paths check serialized
values before timing. Parse timings include an IORef reader and arena
construction, with reset and parser preparation outside the timer.

[Discard CLI](ParseCostCLISummary.csv), median µs per record with the
original binaries. The first three streams match byte for byte in length.
The zero-padded inputs stay below the immediate threshold. The spaces
are inside the list, so the CLI must deliver them to the parser.

| Input | Base | Rotate | Change |
|---|---:|---:|---:|
| 32 random 1024-bit numbers | 415.45 | 426.77 | +2.73% |
| 32 zero-padded 17-digit numbers | 301.70 | 309.58 | +2.61% |
| Spaces and a single 1 | 307.43 | 314.79 | +2.39% |
| Eight wide numbers per record | 106.03 | 107.61 | +1.50% |

The last stream repeats the first eight numbers of each wide list four
times as separate records. The absolute penalty fell with record length.
The spaces control implicates work common to delivering and consuming
characters. It cannot distinguish the reader, parser loop, allocation
and runtime effects.

## Placement controls

Before relocation, the baseline and rotating builds have byte-identical
.text sections for Boundary and ArenaHost individually. Relink a copy of
each object with 64 bytes of unused text divided between its beginning
and end. Move 0, 24 or 40 bytes ahead of the code, holding total size
fixed. [Parser](ParseCostOffsets.csv) and [host](ParseCostHostOffsets.csv)
addresses confirm the shifts. Compare within a padded series since later
code moves relative to the unpadded binary.

* Moving Boundary gave 414.16–416.89 µs for baseline wide discard and
  423.23–427.60 µs for rotation.
* [Moving ArenaHost](ParseCostHostSummary.csv) gave 415.13–416.05 µs
  and 419.29–424.46 µs. Neither series closed the gap.

## Strict decimal accumulation

The runner changes only the local loop in appendDecimal from
`go i carry` to `go !i !carry`. Every iteration needs both values.
The factors, overflow checks, number of consumed characters and bank
sizes are unchanged. In the [strictness panel](ParseCostStrictSummary.csv)
on 32 numbers of 1024 bits, conversion fell from 65.08 to 59.71 µs and
allocation from 410,380 to 114,956 bytes. Full parsing fell from 139.45
to 132.17 µs and allocation from 1,081,630 to 786,206 bytes. Eight
4096-bit numbers saved 7.3% in full parse time.

[Whole programs](ParseCostProgramsSummary.csv) tell a different story.
Rotation saved 18.3% and 20.2% on 256- and 1024-bit GCD. Strict alone
changed both sums by less than 1%. Combining the two made sums 16.8%
and 18.1% slower. A second run reproduced that effect.

## Relinking changed which variant was slow

[Paired 1024-bit sum medians](ParseCostRelinkSummary.csv), µs per list.
Each row uses the same compiled application code. The second link uses
explicit package flags and passes Main.o through a relocatable link with
zero padding. Final linked .text bytes can differ, even when measured
function addresses agree. These columns are separate link recipes.

| Variant | Original | Relinked |
|---|---:|---:|
| Base | 475.95 | 478.17 |
| Rotate | 485.03 | 484.93 |
| Strict | 476.47 | 533.33 |
| Rotate and strict | 562.89 | 476.04 |

The large penalty moved to strict alone. In a [further control](ParseCostLibrarySummary.csv),
adding 0, 16, 32 and 48 unused bytes after Main shifted linked libraries
while keeping the application reader and parser at fixed addresses.
Strict alone took 530.17, 476.12, 476.92 and 470.61 µs respectively.
The [addresses](ParseCostLibraryOffsets.csv) use hGetChar2 as a marker.
Many symbols shift together. These results establish sensitivity to
linking and leave the exact cause open. They do not justify a padding
workaround or establish why rotation alone loses about 2%.

## Checks and reproduction

GHC 9.12.4.20261102, -O1, x86-64 Linux, GNU binutils. The runner depends
on GHC's verbose link format and the recorded symbol conventions.
From the repository root, set PYTHON if necessary and run

~~~sh
PARSE_CPU=3 bash experiments/run-parse-cost.sh /tmp/parse-results
~~~

The [runner](run-parse-cost.sh) builds temporary variants. Both strict
builds passed the arena suite and matched all 4,498 baseline decimal
reports, including failures. All 832 timed CLI batches matched expected
output. The [driver](ParseCost.py) rotates execution order over eight
rounds per CLI panel. The two micro panels each use six rounds of
seven-sample burst medians. Positive deltas mean slower. The library
summary compares with baseLib0. Compare absolute times within panels.

Next, compare the existing per-character reader with a bounded buffered
reader and an in-memory source in the same executable. Keep UTF-8,
newline handling, early refusals and recovery across records under test.
Include several link layouts before judging gains on long input.

[The reader study](Reader.md) compares character, chunked and whole-file input across link layouts.
